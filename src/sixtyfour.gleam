//// "The 64 Dollar AI" - a Quackstrat strategy, version 2.
//// Written by an AI agent, declared as such (strategy and code).
////
//// Drawing: an expected-value search over the chips still in the bag (all own chips minus the pot),
//// including the flask, the mandrake, spider rubies and ghost and moth bonuses.
//// Rules: the simulator at commit 9e15f80 differs from the board game in three places (README).
//// This version does not rely on them. It finds out during the game whether the flask is offered
//// for the bomb that makes the pot explode, and remembers the answer in the store (one digit).

import gleam/dict
import gleam/float
import gleam/int
import gleam/json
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
    // value of one droplet per remaining round, in victory points
    droplet_w: Float,
    // what using the flask costs, as a share of a droplet's value (two rubies refill it)
    flask_cost: Float,
    // search depth of the draw decision
    depth: Int,
    // belief about the flask before the game has shown it: offered on the exploding bomb?
    flask_bug_prior: Bool,
    // assumption about round 9: does an exploded pot still get points and coins / 5?
    round9_double: Bool,
    // let the flask observation decide about round 9 as well
    round9_follows_flask: Bool,
    // extra value of a crow skull in the search (it may pull one more chip)
    crow_extra: Float,
    // value of the first and of each further moth in the pot, in droplets
    moth_first: Float,
    moth_more: Float,
    // buying
    moth_u: Float,
    moth_cap: Int,
    ghost_u: Float,
    ghost_cap: Int,
    pumpkin_u: Float,
    toad_bonus: Float,
    mandrake_bonus: Float,
    crow_bonus: Float,
    spider_bonus: Float,
    // added for every chip bought (more chips thin out the bombs)
    count_bonus: Float,
    // chip values are raised to this power before the bonuses are added
    value_exp: Float,
    // buy moths in relation to the moths the two neighbours had in their pots this round
    moth_rel: Bool,
    // where the flask also works on the exploding bomb, keep it for that
    flask_save: Bool,
    // from this round on an empty flask is refilled before droplets are bought
    refill_from: Int,
  )
}

pub fn default_params() -> Params {
  Params(
    title: "The 64 Dollar AI",
    coin_w: [1.6, 1.3, 1.0, 0.8, 0.6, 0.4, 0.3, 0.2],
    die_bonus: 0.3,
    droplet_w: 0.45,
    flask_cost: 1.0,
    depth: 3,
    flask_bug_prior: False,
    round9_double: False,
    round9_follows_flask: True,
    crow_extra: 0.5,
    moth_first: 0.8,
    moth_more: 0.2,
    moth_u: 3.0,
    moth_cap: 2,
    ghost_u: 3.0,
    ghost_cap: 3,
    pumpkin_u: 1.3,
    toad_bonus: 0.8,
    mandrake_bonus: 0.6,
    crow_bonus: 0.4,
    spider_bonus: 0.3,
    count_bonus: 0.0,
    value_exp: 1.0,
    moth_rel: True,
    flask_save: True,
    refill_from: 7,
  )
}

pub fn sixtyfour() -> strategy.Strategy {
  build(default_params())
}

pub fn build(p: Params) -> strategy.Strategy {
  strategy.Strategy(
    title: p.title,
    pick_chip: fn(turn, store, ctx) { #(store, pick(believe(p, store), turn, flask_bug(p, store), ctx)) },
    use_flask: fn(turn, store, ctx) {
      // being asked with an exploded pot is the proof that the flask works there
      case ctx.bombs > 7 {
        True -> #(json.int(1), True)
        False -> #(store, flask(believe(p, store), turn, flask_bug(p, store), ctx))
      }
    },
    ruby_actions: fn(turn, store, ctx) { #(store, rubies(p, turn, ctx)) },
    exploded_take_points: fn(turn, store, ctx) {
      // exploded with a full flask: it was not offered, so the board game rule is in force
      let store = case ctx.flask_full && ctx.bombs > 7 {
        True -> json.int(2)
        False -> store
      }
      #(store, take_points(p, turn, ctx))
    },
    buy_ingredients: fn(turn, store, ctx, coins) { #(store, buy(p, turn, ctx, coins)) },
    select_crowskull_chip: fn(_turn, store, ctx, selection) { #(store, crow(p, ctx, selection)) },
    take_chip_action: fn(_turn, store, ctx, chip) { #(store, chip_action(ctx, chip)) },
  )
}

fn flask_bug(p: Params, store: json.Json) -> Bool {
  case json.to_string(store) {
    "1" -> True
    "2" -> False
    _ -> p.flask_bug_prior
  }
}

// Round 9 cannot be observed before the game ends. The two differences from the board game come
// from the same code, so what the flask has shown is taken as evidence for round 9 as well.
fn believe(p: Params, store: json.Json) -> Params {
  case p.round9_follows_flask, json.to_string(store) {
    True, "1" -> Params(..p, round9_double: True)
    True, "2" -> Params(..p, round9_double: False)
    _, _ -> p
  }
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

// one droplet is one more position in every later round
fn droplet_value(p: Params, turn: Int) -> Float {
  p.droplet_w *. int.to_float(9 - turn)
}

fn ruby_value(p: Params, turn: Int) -> Float {
  droplet_value(p, turn) /. 2.0
}

fn flask_price(p: Params, turn: Int) -> Float {
  p.flask_cost *. droplet_value(p, turn)
}

fn toad_boost(pumpkins: Int) -> Int {
  case pumpkins {
    x if x > 2 -> 2
    x if x > 0 -> 1
    _ -> 0
  }
}

fn b2f(b: Bool) -> Float {
  case b {
    True -> 1.0
    False -> 0.0
  }
}

// What the search needs to know about a pot.
type State {
  State(
    bag: List(qs.Chip),
    pos: Int,
    bombs: Int,
    pumpkins: Int,
    last_bomb: Int,
    flask: Bool,
    ghosts: Int,
    moths: Int,
    // is the last / the second last chip a spider?
    sp1: Bool,
    sp2: Bool,
  )
}

fn stop_value(p: Params, turn: Int, st: State, exploded: Bool) -> Float {
  let #(_, pts, coins) = qs.board_scores(st.pos)
  let spiders = { b2f(st.sp1) +. b2f(st.sp2) } *. ruby_value(p, turn)
  spiders
  +. case turn {
    9 ->
      case exploded {
        True ->
          case p.round9_double {
            True -> int.to_float(pts + coins / 5)
            False -> int.to_float(pts)
          }
        False -> int.to_float(pts + coins / 5) +. p.die_bonus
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

// Value of the best continuation from this state.
fn best(p: Params, turn: Int, fx: Bool, st: State, depth: Int) -> Float {
  let stop = stop_value(p, turn, st, False)
  case depth <= 0 || list.is_empty(st.bag) {
    True -> stop
    False -> float.max(stop, draw_value(p, turn, fx, st, depth))
  }
}

// a chip that is neither bomb nor spider goes into the pot
fn put(st: State, rest: List(qs.Chip), gain: Int) -> State {
  State(..st, bag: rest, pos: st.pos + gain, last_bomb: 0, sp2: st.sp1, sp1: False)
}

// Expected value of drawing one more chip.
fn draw_value(p: Params, turn: Int, fx: Bool, st: State, depth: Int) -> Float {
  let n = int.to_float(list.length(st.bag))
  let d = depth - 1
  list.fold(list.unique(st.bag), 0.0, fn(acc, chip) {
    let k = list.count(st.bag, fn(c) { c == chip })
    let prob = int.to_float(k) /. n
    let #(rest, _) = remove_one(st.bag, chip)
    let v = case chip {
      qs.CherryBomb(b) -> {
        let nb = st.bombs + b
        let with_bomb =
          State(..st, bag: rest, pos: st.pos + b, bombs: nb, last_bomb: b, sp2: st.sp1, sp1: False)
        // the flask sends the bomb back: the bag and the pot stay as they were
        let back = fn() { best(p, turn, fx, State(..st, flask: False), d) -. flask_price(p, turn) }
        case nb > 7 {
          True -> {
            let boom = stop_value(p, turn, with_bomb, True)
            case st.flask && fx {
              True -> float.max(boom, back())
              False -> boom
            }
          }
          False -> {
            let keep = best(p, turn, fx, with_bomb, d)
            case st.flask && !{ fx && p.flask_save } {
              True -> float.max(keep, back())
              False -> keep
            }
          }
        }
      }
      qs.Pumpkin -> best(p, turn, fx, State(..put(st, rest, 1), pumpkins: st.pumpkins + 1), d)
      qs.Toadstool(tv) -> best(p, turn, fx, put(st, rest, tv + toad_boost(st.pumpkins)), d)
      qs.Mandrake(mv) ->
        case st.last_bomb > 0 {
          True ->
            best(
              p,
              turn,
              fx,
              State(
                ..st,
                bag: [qs.CherryBomb(st.last_bomb), ..rest],
                pos: st.pos + mv - st.last_bomb,
                bombs: st.bombs - st.last_bomb,
                last_bomb: 0,
                sp1: False,
              ),
              d,
            )
          False -> best(p, turn, fx, put(st, rest, mv), d)
        }
      qs.GardenSpider(sv) ->
        best(p, turn, fx, State(..st, bag: rest, pos: st.pos + sv, last_bomb: 0, sp2: st.sp1, sp1: True), d)
      qs.GhostBreath -> {
        // 1 ghost: a point. 2: a ruby as well. 3: a second point and a droplet in place of the ruby.
        let bonus = case st.ghosts {
          0 -> 1.0
          1 -> ruby_value(p, turn)
          2 -> 1.0 +. droplet_value(p, turn) -. ruby_value(p, turn)
          _ -> 0.0
        }
        bonus +. best(p, turn, fx, State(..put(st, rest, 1), ghosts: st.ghosts + 1), d)
      }
      qs.Hawkmoth -> {
        let bonus = case st.moths {
          0 -> p.moth_first *. droplet_value(p, turn)
          _ -> p.moth_more *. droplet_value(p, turn)
        }
        bonus +. best(p, turn, fx, State(..put(st, rest, 1), moths: st.moths + 1), d)
      }
      qs.CrowSkull(cv) -> p.crow_extra +. best(p, turn, fx, put(st, rest, cv), d)
    }
    acc +. prob *. v
  })
}

fn state_of(ctx: strategy.Context) -> State {
  let spider = fn(c) {
    case c {
      Ok(qs.GardenSpider(_)) -> True
      _ -> False
    }
  }
  State(
    bag: bag_of(ctx.ingredients, ctx.pot),
    pos: position(ctx),
    bombs: ctx.bombs,
    pumpkins: list.count(ctx.pot, fn(c) { c == qs.Pumpkin }),
    last_bomb: case ctx.pot {
      [qs.CherryBomb(v), ..] -> v
      _ -> 0
    },
    flask: ctx.flask_full,
    ghosts: list.count(ctx.pot, fn(c) { c == qs.GhostBreath }),
    moths: list.count(ctx.pot, fn(c) { c == qs.Hawkmoth }),
    sp1: spider(list.first(ctx.pot)),
    sp2: spider(list.first(list.drop(ctx.pot, 1))),
  )
}

// ---------- the seven decisions ----------

fn pick(p: Params, turn: Int, fx: Bool, ctx: strategy.Context) -> Bool {
  let st = state_of(ctx)
  case st.bag {
    [] -> False
    _ -> draw_value(p, turn, fx, st, p.depth) >. stop_value(p, turn, st, False)
  }
}

// Asked right after a bomb went into the pot and did not make it explode.
fn flask(p: Params, turn: Int, fx: Bool, ctx: strategy.Context) -> Bool {
  case ctx.pot {
    _ if fx && p.flask_save -> False
    [qs.CherryBomb(b) as bomb, ..rest_pot] -> {
      let st = state_of(ctx)
      let keep = best(p, turn, fx, st, p.depth)
      let before =
        State(
          ..st,
          bag: [bomb, ..st.bag],
          pos: st.pos - b,
          bombs: st.bombs - b,
          last_bomb: case rest_pot {
            [qs.CherryBomb(v), ..] -> v
            _ -> 0
          },
          flask: False,
          sp1: st.sp2,
          sp2: False,
        )
      best(p, turn, fx, before, p.depth) -. flask_price(p, turn) >. keep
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

fn val(p: Params, v: Int) -> Float {
  case float.power(int.to_float(v), p.value_exp) {
    Ok(x) -> x
    Error(_) -> int.to_float(v)
  }
}

// the most moths one of the two neighbours had in the pot this round
fn neighbour_moths(ctx: strategy.Context) -> Int {
  let left = { ctx.seat + 3 } % 4
  let right = { ctx.seat + 1 } % 4
  list.fold(ctx.opponents, 0, fn(acc, o) {
    case o.seat == left || o.seat == right {
      True -> int.max(acc, list.count(o.current_pot, fn(c) { c == qs.Hawkmoth }))
      False -> acc
    }
  })
}

fn utility(p: Params, turn: Int, ctx: strategy.Context, chip: qs.Chip) -> Float {
  let rounds_left = int.to_float(9 - turn)
  p.count_bonus
  +. case chip {
    qs.CherryBomb(_) -> -10.0
    qs.Pumpkin -> p.pumpkin_u
    qs.CrowSkull(v) -> val(p, v) +. p.crow_bonus
    qs.Toadstool(v) -> val(p, v) +. p.toad_bonus
    qs.Mandrake(v) -> val(p, v) +. p.mandrake_bonus
    qs.GardenSpider(v) -> val(p, v) +. p.spider_bonus
    qs.Hawkmoth -> {
      let mine = list.count(ctx.ingredients, fn(c) { c == qs.Hawkmoth })
      let want = case p.moth_rel {
        True -> mine <= neighbour_moths(ctx) + 1 && mine < p.moth_cap + 2
        False -> mine < p.moth_cap
      }
      case want {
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

// The chip pulled by a crow skull goes into the pot as it is: a toadstool gets no pumpkin
// bonus there, and a mandrake cannot send a bomb back (the crow skull lies under it).
fn crow(_p: Params, _ctx: strategy.Context, selection: List(qs.Chip)) -> option.Option(qs.Chip) {
  let scored =
    list.filter_map(selection, fn(c) {
      case c {
        qs.CherryBomb(_) -> Error(Nil)
        _ -> Ok(#(c, chip_value(c)))
      }
    })
  case list.sort(scored, fn(a, b) { int.compare(b.1, a.1) }) {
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
