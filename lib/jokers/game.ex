defmodule Jokers.Game do
  @moduledoc """
  One game of Jokers: the board, the cards, and whose turn it is.

  These are plain functions on a `%Game{}` struct; `Jokers.GameServer` keeps a game in a
  process so every player sees the same one.
  """

  alias Jokers.{Board, Cards}

  @discards_to_come_out 5

  defstruct [
    :board,
    :dealer,
    # nil once the game is over
    :turn,
    # the colors on the winning team, once there is one
    :winners,
    hands: %{},
    draw_pile: [],
    # each player discards (and plays) onto their own pile
    discard_piles: %{},
    # the last card each player played or discarded, shown to everyone; unlike the discard
    # piles, it is kept when the piles are shuffled into a new draw pile
    last_played: %{},
    # consecutive discards for each player
    discard_counts: %{},
    # every play and discard this game, newest first, so players can step back through the
    # game and see what each move did; only what everyone could see goes in, never a hand
    history: []
  ]

  @type t :: %__MODULE__{
          board: Board.t(),
          dealer: Board.color(),
          turn: Board.color() | nil,
          winners: list(Board.color()) | nil,
          hands: %{Board.color() => list(tuple)},
          draw_pile: list(tuple),
          discard_piles: %{Board.color() => list(tuple)},
          last_played: %{Board.color() => tuple | nil},
          discard_counts: %{Board.color() => non_neg_integer()},
          history: list(history_entry())
        }

  @typedoc """
  One play or discard: who made it, the card, the board before and after it (they differ after
  a discard only when a 5th discard in a row brought a marble out), and the last card each
  player had played once it was over.
  """
  @type history_entry :: %{
          player: Board.color(),
          card: tuple(),
          discard: boolean(),
          before: Board.t(),
          after: Board.t(),
          last_played: %{Board.color() => tuple | nil}
        }

  @type error :: :game_over | :not_your_turn | :not_in_hand | :must_play | :illegal_move

  @doc """
  Deals a new game. Options:

    * `:dealer` - the dealing color (defaults to the last seat, so the first seat plays first)
    * `:deck` - the cards to deal from, top card first (defaults to three shuffled decks)
  """
  @spec new(4 | 6, keyword()) :: t()
  def new(player_num, opts \\ []) do
    board = Board.new(player_num)
    dealer = Keyword.get(opts, :dealer, List.last(board.seats))
    first = next_seat(board, dealer)

    # each player gets six cards in a row rather than one at a time around the table; after a
    # fair shuffle any six cards are as likely to be good as any other, so no seat is favored
    {hands, draw_pile} =
      board.seats
      |> rotate_to(first)
      |> Enum.map_reduce(Keyword.get(opts, :deck, Cards.decks()), fn color, pile ->
        %{hand: hand, draw_pile: pile} = Cards.deal(pile, [])
        {{color, hand}, pile}
      end)

    %__MODULE__{
      board: board,
      dealer: dealer,
      turn: first,
      hands: Map.new(hands),
      draw_pile: draw_pile,
      discard_piles: Map.new(board.seats, &{&1, []}),
      last_played: Map.new(board.seats, &{&1, nil}),
      discard_counts: Map.new(board.seats, &{&1, 0})
    }
  end

  @doc "Deals the next game; the deal passes to the player on the dealer's left."
  @spec next_game(t()) :: t()
  def next_game(game) do
    new(length(game.board.seats), dealer: next_seat(game.board, game.dealer))
  end

  @doc "The legal moves for each card in a player's hand (see `Jokers.Board.legal_moves/3`)."
  @spec legal_moves(t(), Board.color()) :: %{tuple => list({list(Board.step()), Board.t()})}
  def legal_moves(game, player) do
    game.hands[player]
    |> Enum.uniq()
    |> Map.new(&{&1, Board.legal_moves(game.board, player, &1)})
  end

  @doc "True when none of the player's cards can be played, so they have to discard."
  @spec must_discard?(t(), Board.color()) :: boolean()
  def must_discard?(game, player) do
    game |> legal_moves(player) |> Enum.all?(fn {_card, moves} -> moves == [] end)
  end

  @spec play(t(), Board.color(), tuple(), list(Board.step())) :: {:ok, t()} | {:error, error()}
  def play(game, player, card, steps) do
    with :ok <- check_turn(game, player),
         :ok <- check_card(game, player, card),
         {:ok, board} <- Board.play(game.board, player, card, steps) do
      before = game.board
      game = %{game | board: board, discard_counts: Map.put(game.discard_counts, player, 0)}
      {:ok, game |> end_turn(player, card) |> record(player, card, false, before)}
    end
  end

  @doc "Discards a card face up. Only allowed when the player has no legal move."
  @spec discard(t(), Board.color(), tuple()) :: {:ok, t()} | {:error, error()}
  def discard(game, player, card) do
    with :ok <- check_turn(game, player),
         :ok <- check_card(game, player, card),
         :ok <- if(must_discard?(game, player), do: :ok, else: {:error, :must_play}) do
      before = game.board
      game = count_discard(game, player)
      {:ok, game |> end_turn(player, card) |> record(player, card, true, before)}
    end
  end

  # the 5th discard in a row brings a marble out, if one can come out, and starts the count again
  defp count_discard(game, player) do
    case game.discard_counts[player] + 1 do
      @discards_to_come_out ->
        board =
          case Board.come_out(game.board, Board.acting_color(game.board, player)) do
            {:ok, board} -> board
            :error -> game.board
          end

        %{game | board: board, discard_counts: Map.put(game.discard_counts, player, 0)}

      count ->
        %{game | discard_counts: Map.put(game.discard_counts, player, count)}
    end
  end

  @doc """
  What `player` is allowed to see: everything except the other players' hands, which are
  shown only as a number of cards.
  """
  @spec view(t(), Board.color()) :: map()
  def view(game, player) do
    %{
      board: game.board,
      dealer: game.dealer,
      turn: game.turn,
      winners: game.winners,
      hand: game.hands[player],
      hand_sizes: Map.new(game.hands, fn {color, hand} -> {color, length(hand)} end),
      last_played: game.last_played,
      discard_counts: game.discard_counts,
      # oldest first, to step through in order
      history: Enum.reverse(game.history)
    }
  end

  defp record(game, player, card, discard, before) do
    entry = %{
      player: player,
      card: card,
      discard: discard,
      before: before,
      after: game.board,
      last_played: game.last_played
    }

    %{game | history: [entry | game.history]}
  end

  defp check_turn(%{winners: winners}, _player) when winners != nil, do: {:error, :game_over}
  defp check_turn(%{turn: player}, player), do: :ok
  defp check_turn(_game, _player), do: {:error, :not_your_turn}

  defp check_card(game, player, card) do
    if card in game.hands[player], do: :ok, else: {:error, :not_in_hand}
  end

  # the played or discarded card goes on the player's discard pile, the player draws, and
  # play passes to the left unless the player's team has won
  defp end_turn(game, player, card) do
    %{hand: hand, discard_pile: pile} =
      Cards.discard(card, game.hands[player], game.discard_piles[player])

    piles = Map.put(game.discard_piles, player, pile)
    {hand, draw_pile, piles} = draw(game.draw_pile, hand, piles)

    game = %{
      game
      | hands: Map.put(game.hands, player, hand),
        draw_pile: draw_pile,
        discard_piles: piles,
        last_played: Map.put(game.last_played, player, card)
    }

    if Board.team_won?(game.board, player) do
      %{game | winners: [player | Board.teammates(game.board, player)], turn: nil}
    else
      %{game | turn: next_seat(game.board, player)}
    end
  end

  # when the draw pile runs out, every player's discard pile is shuffled into a new one
  defp draw([], hand, piles) do
    %{hand: hand, draw_pile: draw_pile} =
      Cards.draw([], hand, piles |> Map.values() |> Enum.concat())

    {hand, draw_pile, Map.new(piles, fn {color, _pile} -> {color, []} end)}
  end

  defp draw(draw_pile, hand, piles) do
    %{hand: hand, draw_pile: draw_pile} = Cards.draw(draw_pile, hand, [])
    {hand, draw_pile, piles}
  end

  defp next_seat(board, color) do
    rotate_to(board.seats, color) |> Enum.at(1)
  end

  # the seats in turn order, starting with `color`
  defp rotate_to(seats, color) do
    {before, rest} = Enum.split_while(seats, &(&1 != color))
    rest ++ before
  end
end
