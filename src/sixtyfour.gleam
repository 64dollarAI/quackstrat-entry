//// "The 64 Dollar AI" - a Quackstrat strategy.
//// Written by an AI agent, declared as such (strategy and code).
////
//// Idea: every draw decision is a small expected-value search over the chips that are
//// still in the bag (all own chips minus the pot). A coin is worth a number of victory
//// points that falls from round to round; an explosion means "points or coins, not both".
////
//// It leans on two things the reference simulator did at commit 9e15f80:
////  - the flask may send back the very bomb that would make the pot explode;
////  - in round 9 an exploded pot still scores its points and its coins / 5.
//// If either is changed, the search still works but the numbers in default_params()
//// should be tuned again.

import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option
import qs
import strategy

pub type Params {
  Params(
    title: String,
    // value of one coin in victory points, rounds 1 to 8
    coin_w: List(Float),
    // value of staying eligible for the bonus die
    die_bonus: Float,
    // cost of using up the flask in round 1 (falls linearly to 0 in round 9)
    flask_cost: Float,
    // search depth of the draw decision
    depth: Int,
    moth_u: Float,
    moth_cap: Int,
    ghost_u: Float,
    ghost_cap: Int,
    pumpkin_u: Float,
    toad_bonus: Float,
    mandrake_bonus: Float,
    crow_bonus: Float,
    spider_bonus: Float,
    // from this round on an empty flask is refilled before droplets are bought
    refill_from: Int,
  )
}

pub fn default_params() -> Params {
  Params(
    title: "The 64 Dollar AI",
    coin_w: [1.6, 1.3, 1.0, 0.8, 0.6, 0.4, 0.3, 0.2],
    die_bonus: 0.3,
    flask_cost: 1.0,
    depth: 3,
    moth_u: 3.0,
    moth_cap: 2,
    ghost_u: 3.0,
    ghost_cap: 3,
    pumpkin_u: 1.3,
    toad_bonus: 0.8,
    mandrake_bonus: 0.6,
    crow_bonus: 0.4,
    spider_bonus: 0.3,
    refill_from: 7,
  )
}

pub fn sixtyfour() -> strategy.Strategy {
  build(default_params())
}

pub fn build(p: Params) -> strategy.Strategy {
  strategy.Strategy(
    title: p.title,
    pick_chip: fn(turn, store, ctx) { #(store, pick(p, turn, ctx)) },
    use_flask: fn(turn, store, ctx) { #(store, flask(p, turn, ctx)) },
    ruby_actions: fn(turn, store, ctx) { #(store, rubies(p, turn, ctx)) },
    exploded_take_points: fn(turn, store, ctx) { #(store, take_points(p, turn, ctx)) },
    buy_ingredients: fn(turn, store, ctx, coins) { #(store, buy(p, turn, ctx, coins)) },
    select_crowskull_chip: fn(_turn, store, ctx, selection) { #(store, crow(p, ctx, selection)) },
    take_chip_action: fn(_turn, store, ctx, chip) { #(store, chip_action(ctx, chip)) },
  )
}

// ---------- helpers ----------

fn chip_value(chip: qs.Chip) -> Int {
  case chip {
    qs.CherryBomb(v) -> v
    qs.Pumpkin -> 1
    qs.CrowSkull(v) -> v
    qs.Toadstool(v) -> v
    qs.Mandrake(v) -> v
    qs.Hawkmoth -> 1
    qs.GardenSpider(v) -> v
    qs.GhostBreath -> 1
  }
}

fn position(ctx: strategy.Context) -> Int {
  ctx.droplet + ctx.rat_tails + list.fold(ctx.pot, 0, fn(acc, c) { acc + chip_value(c) })
}

fn remove_one(xs: List(qs.Chip), c: qs.Chip) -> #(List(qs.Chip), Bool) {
  case xs {
    [] -> #([], False)
    [x, ..rest] if x == c -> #(rest, True)
    [x, ..rest] -> {
      let #(r, found) = remove_one(rest, c)
      #([x, ..r], found)
    }
  }
}

// The chips still in the bag: everything owned minus the pot. A toadstool in the pot may
// carry a pumpkin bonus, so its base value is tried as shown, then one and two lower.
fn bag_of(ingredients: List(qs.Chip), pot: List(qs.Chip)) -> List(qs.Chip) {
  list.fold(pot, ingredients, fn(bag, chip) {
    case chip {
      qs.Toadstool(v) -> {
        let #(b1, f1) = remove_one(bag, qs.Toadstool(v))
        case f1 {
          True -> b1
          False -> {
            let #(b2, f2) = remove_one(bag, qs.Toadstool(v - 1))
            case f2 {
              True -> b2
              False -> {
                let #(b3, _) = remove_one(bag, qs.Toadstool(v - 2))
                b3
              }
            }
          }
        }
      }
      _ -> {
        let #(b, _) = remove_one(bag, chip)
        b
      }
    }
  })
}

fn coin_weight(p: Params, turn: Int) -> Float {
  case list.drop(p.coin_w, turn - 1) {
    [w, ..] -> w
    [] -> 0.2
  }
}

fn flask_price(p: Params, turn: Int) -> Float {
  p.flask_cost *. int.to_float(9 - turn) /. 8.0
}

fn stop_value(p: Params, turn: Int, pos: Int, exploded: Bool) -> Float {
  let #(_, pts, coins) = qs.board_scores(pos)
  case turn {
    // last round: unspent coins become points, an explosion only loses the die
    9 ->
      int.to_float(pts + coins / 5)
      +. case exploded {
        True -> 0.0
        False -> p.die_bonus
      }
    _ -> {
      let cv = coin_weight(p, turn) *. int.to_float(coins)
      case exploded {
        True -> float.max(int.to_float(pts), cv)
        False -> int.to_float(pts) +. cv +. p.die_bonus
      }
    }
  }
}

fn toad_boost(pumpkins: Int) -> Int {
  case pumpkins {
    x if x > 2 -> 2
    x if x > 0 -> 1
    _ -> 0
  }
}

// Value of the best continuation from this state.
fn best(
  p: Params,
  turn: Int,
  bag: List(qs.Chip),
  pos: Int,
  bombs: Int,
  pumpkins: Int,
  last_bomb: Int,
  flask_full: Bool,
  depth: Int,
) -> Float {
  let stop = stop_value(p, turn, pos, False)
  case depth <= 0 || list.is_empty(bag) {
    True -> stop
    False ->
      float.max(stop, draw_value(p, turn, bag, pos, bombs, pumpkins, last_bomb, flask_full, depth))
  }
}

// Expected value of drawing one more chip.
fn draw_value(
  p: Params,
  turn: Int,
  bag: List(qs.Chip),
  pos: Int,
  bombs: Int,
  pumpkins: Int,
  last_bomb: Int,
  flask_full: Bool,
  depth: Int,
) -> Float {
  let n = int.to_float(list.length(bag))
  list.fold(list.unique(bag), 0.0, fn(acc, chip) {
    let k = list.count(bag, fn(c) { c == chip })
    let prob = int.to_float(k) /. n
    let #(rest, _) = remove_one(bag, chip)
    let d = depth - 1
    let v = case chip {
      qs.CherryBomb(b) -> {
        let nb = bombs + b
        case nb > 7 {
          True ->
            case flask_full {
              // the flask puts the bomb back; the bag stays as it was
              True ->
                best(p, turn, bag, pos, bombs, pumpkins, last_bomb, False, d)
                -. flask_price(p, turn)
              False -> stop_value(p, turn, pos + b, True)
            }
          False -> best(p, turn, rest, pos + b, nb, pumpkins, b, flask_full, d)
        }
      }
      qs.Pumpkin -> best(p, turn, rest, pos + 1, bombs, pumpkins + 1, 0, flask_full, d)
      qs.Toadstool(tv) ->
        best(p, turn, rest, pos + tv + toad_boost(pumpkins), bombs, pumpkins, 0, flask_full, d)
      qs.Mandrake(mv) ->
        case last_bomb > 0 {
          True ->
            best(
              p,
              turn,
              [qs.CherryBomb(last_bomb), ..rest],
              pos + mv - last_bomb,
              bombs - last_bomb,
              pumpkins,
              0,
              flask_full,
              d,
            )
          False -> best(p, turn, rest, pos + mv, bombs, pumpkins, 0, flask_full, d)
        }
      other -> best(p, turn, rest, pos + chip_value(other), bombs, pumpkins, 0, flask_full, d)
    }
    acc +. prob *. v
  })
}

fn pumpkins_in(pot: List(qs.Chip)) -> Int {
  list.count(pot, fn(c) { c == qs.Pumpkin })
}

fn last_bomb_of(pot: List(qs.Chip)) -> Int {
  case pot {
    [qs.CherryBomb(v), ..] -> v
    _ -> 0
  }
}

// ---------- the seven decisions ----------

fn pick(p: Params, turn: Int, ctx: strategy.Context) -> Bool {
  let bag = bag_of(ctx.ingredients, ctx.pot)
  case bag {
    [] -> False
    _ -> {
      let pos = position(ctx)
      let pk = pumpkins_in(ctx.pot)
      let lb = last_bomb_of(ctx.pot)
      let stop = stop_value(p, turn, pos, False)
      let draw = draw_value(p, turn, bag, pos, ctx.bombs, pk, lb, ctx.flask_full, p.depth)
      draw >. stop
    }
  }
}

// Asked right after a bomb went into the pot (ctx already contains it).
fn flask(p: Params, turn: Int, ctx: strategy.Context) -> Bool {
  case ctx.pot {
    [qs.CherryBomb(b) as bomb, ..rest_pot] -> {
      let bag = bag_of(ctx.ingredients, ctx.pot)
      let pos = position(ctx)
      let pk = pumpkins_in(ctx.pot)
      let keep = case ctx.bombs > 7 {
        True -> stop_value(p, turn, pos, True)
        False -> best(p, turn, bag, pos, ctx.bombs, pk, b, True, p.depth)
      }
      let back =
        best(p, turn, [bomb, ..bag], pos - b, ctx.bombs - b, pk, last_bomb_of(rest_pot), False, p.depth)
        -. flask_price(p, turn)
      back >. keep
    }
    _ -> False
  }
}

fn take_points(p: Params, turn: Int, ctx: strategy.Context) -> Bool {
  case turn {
    9 -> True
    _ -> {
      let #(_, pts, coins) = qs.board_scores(position(ctx))
      int.to_float(pts) >=. coin_weight(p, turn) *. int.to_float(coins)
    }
  }
}

fn rubies(p: Params, turn: Int, ctx: strategy.Context) -> List(qs.RubyAction) {
  let actions = ctx.rubies / 2
  case turn >= 9 || actions <= 0 {
    True -> []
    False ->
      case !ctx.flask_full && turn >= p.refill_from {
        True -> [qs.RefillFlask, ..list.repeat(qs.MoveDroplet, actions - 1)]
        False -> list.repeat(qs.MoveDroplet, actions)
      }
  }
}

fn kind(chip: qs.Chip) -> Int {
  case chip {
    qs.CherryBomb(_) -> 0
    qs.Pumpkin -> 1
    qs.CrowSkull(_) -> 2
    qs.Toadstool(_) -> 3
    qs.Mandrake(_) -> 4
    qs.Hawkmoth -> 5
    qs.GardenSpider(_) -> 6
    qs.GhostBreath -> 7
  }
}

fn utility(p: Params, turn: Int, ctx: strategy.Context, chip: qs.Chip) -> Float {
  let rounds_left = int.to_float(9 - turn)
  case chip {
    qs.CherryBomb(_) -> -10.0
    qs.Pumpkin -> p.pumpkin_u
    qs.CrowSkull(v) -> int.to_float(v) +. p.crow_bonus
    qs.Toadstool(v) -> int.to_float(v) +. p.toad_bonus
    qs.Mandrake(v) -> int.to_float(v) +. p.mandrake_bonus
    qs.GardenSpider(v) -> int.to_float(v) +. p.spider_bonus
    qs.Hawkmoth -> {
      let mine = list.count(ctx.ingredients, fn(c) { c == qs.Hawkmoth })
      case mine < p.moth_cap {
        True -> 1.0 +. p.moth_u *. rounds_left /. 8.0
        False -> 1.0
      }
    }
    qs.GhostBreath -> {
      let mine = list.count(ctx.ingredients, fn(c) { c == qs.GhostBreath })
      case mine < p.ghost_cap {
        True -> 1.0 +. p.ghost_u *. rounds_left /. 8.0
        False -> 1.0
      }
    }
  }
}

fn buy(p: Params, turn: Int, ctx: strategy.Context, coins: Int) -> List(qs.Chip) {
  case turn >= 9 {
    True -> []
    False -> {
      let offers =
        dict.to_list(qs.available_chip_costs(turn))
        |> list.filter(fn(o) { o.1 <= coins })
        |> list.map(fn(o) { #(o.0, o.1, utility(p, turn, ctx, o.0)) })
      // best single chip
      let single =
        list.fold(offers, #([], 0.0), fn(acc, o) {
          case o.2 >. acc.1 {
            True -> #([o.0], o.2)
            False -> acc
          }
        })
      // best pair of two different kinds
      let pair =
        list.fold(offers, single, fn(acc, a) {
          list.fold(offers, acc, fn(acc2, b) {
            case kind(a.0) < kind(b.0) && a.1 + b.1 <= coins && a.2 +. b.2 >. acc2.1 {
              True -> #([a.0, b.0], a.2 +. b.2)
              False -> acc2
            }
          })
        })
      pair.0
    }
  }
}

fn crow(p: Params, ctx: strategy.Context, selection: List(qs.Chip)) -> option.Option(qs.Chip) {
  let pk = pumpkins_in(ctx.pot)
  let scored =
    list.filter_map(selection, fn(c) {
      case c {
        qs.CherryBomb(_) -> Error(Nil)
        qs.Toadstool(v) -> Ok(#(c, int.to_float(v + toad_boost(pk))))
        qs.Mandrake(v) ->
          // a mandrake right after the crow skull cannot send a bomb back
          Ok(#(c, int.to_float(v) -. p.mandrake_bonus))
        _ -> Ok(#(c, int.to_float(chip_value(c))))
      }
    })
  case list.sort(scored, fn(a, b) { float.compare(b.1, a.1) }) {
    [#(c, _), ..] -> option.Some(c)
    [] -> option.None
  }
}

fn chip_action(ctx: strategy.Context, chip: qs.Chip) -> Bool {
  case chip {
    qs.Mandrake(_) ->
      // sending a bomb back only helps while there is something left to draw
      !list.is_empty(bag_of(ctx.ingredients, ctx.pot))
    _ -> True
  }
}
