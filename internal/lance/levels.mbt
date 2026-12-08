///|
/// The layer kinds a page's `layers` spell, innermost first.
const LAYER_ALL_VALID_ITEM : Int32 = 1

///|
const LAYER_ALL_VALID_LIST : Int32 = 2

///|
const LAYER_NULLABLE_ITEM : Int32 = 3

///|
const LAYER_NULLABLE_LIST : Int32 = 4

///|
const LAYER_EMPTYABLE_LIST : Int32 = 5

///|
const LAYER_NULL_AND_EMPTY_LIST : Int32 = 6

///|
/// How many definition levels a layer takes: none for an all-valid one,
/// two for a list that may be null and empty, one for every other.
fn def_levels_of(kind : Int32) -> Int32 {
  if kind == LAYER_NULL_AND_EMPTY_LIST {
    2
  } else if kind == LAYER_ALL_VALID_ITEM || kind == LAYER_ALL_VALID_LIST {
    0
  } else {
    1
  }
}

///|
/// Whether a layer is a list's.
fn is_list_layer(kind : Int32) -> Bool {
  kind == LAYER_ALL_VALID_LIST ||
  kind == LAYER_NULLABLE_LIST ||
  kind == LAYER_EMPTYABLE_LIST ||
  kind == LAYER_NULL_AND_EMPTY_LIST
}

///|
/// One layer of a leaf's chain — the leaf's own layer first, then each one
/// that contains it — as the page's levels are unravelled through it: the
/// definition levels that mean a present value, a null and an empty list
/// at this layer; the slots of the node the layer stands for, each with
/// its definition level; and, for a list, where each of its lists starts
/// in the slots of the node it holds and whether the list is null.
priv struct Layer {
  kind : Int32
  valid_level : Int32
  slot_def : Array[Int32]
  offsets : Array[Int64]
  list_valid : Array[Bool]
}

///|
/// The page's levels unravelled, layer by layer from the leaf outward, the
/// way the format's own reader does it: the entries a list starts are
/// kept for the layer above it with their repetition level less one, a
/// null, an empty or an invisible list adding no list below, and every
/// other layer passing its entries on. A level outside its layers is
/// refused.
fn unravel(
  page : LeafPage,
  path : String,
) -> Array[Layer] raise @types.DataError {
  let kinds = page.layers
  let count = kinds.length()
  // The levels a present value and each layer's null and empty spell: one
  // past the count of definition levels.
  let max_level = count_def_levels(kinds)
  let max_rep = count_lists(kinds)
  for level in page.def {
    if level < 0 || level > max_level {
      raise malformed(
        "column \"\{path}\": a definition level \{level} outside the \{max_level} its layers spell",
      )
    }
  }
  for level in page.rep {
    if level < 0 || level > max_rep {
      raise malformed(
        "column \"\{path}\": a repetition level \{level} outside the \{max_rep} list layers its page spells",
      )
    }
  }
  let layers : Array[Layer] = []
  let mut rep_cur : Array[Int32] = page.rep
  let mut def_cur : Array[Int32] = page.def
  // The top level of each run of item layers — the layers between two
  // lists — read from the outside in: a run's top is the level past its
  // outermost layer, and every layer of the run shares it.
  let after : Array[Int32] = []
  let mut sum = 0
  for kind in kinds {
    sum = sum + def_levels_of(kind)
    after.push(sum)
  }
  let run_tops : Array[Int32] = Array::make(count, 0)
  let mut top = -1
  for j = count - 1; j >= 0; j = j - 1 {
    if is_list_layer(kinds[j]) {
      top = -1
    } else {
      if top < 0 {
        top = after[j]
      }
      run_tops[j] = top
    }
  }
  let mut base = 0
  for j = 0; j < count; j = j + 1 {
    let kind = kinds[j]
    let valid_level = base
    base = base + def_levels_of(kind)
    let null_level = if kind == LAYER_NULLABLE_ITEM ||
      kind == LAYER_NULLABLE_LIST ||
      kind == LAYER_NULL_AND_EMPTY_LIST {
      valid_level + 1
    } else {
      -1
    }
    let empty_level = if kind == LAYER_EMPTYABLE_LIST {
      valid_level + 1
    } else if kind == LAYER_NULL_AND_EMPTY_LIST {
      valid_level + 2
    } else {
      -1
    }
    if j > 0 && is_list_layer(kind) {
      // The highest definition level still visible at this depth: past it
      // an entry is an outer layer's null or empty list, kept for that
      // layer and taking no item here.
      let mut top = valid_level
      if null_level > top {
        top = null_level
      }
      if empty_level > top {
        top = empty_level
      }
      let upper_null = top
      // A null struct directly above this list hides the list, and so
      // does one above that one, until a list or an all-valid layer.
      for outer = j + 1; outer < count; outer = outer + 1 {
        if kinds[outer] == LAYER_NULLABLE_ITEM {
          top = top + 1
        } else if kinds[outer] != LAYER_ALL_VALID_ITEM {
          break
        }
      }
      // Where each list starts among the items of the layer below, plus the
      // trailing total (`offsets.length() == list_valid.length() + 1`).
      let offsets : Array[Int64] = []
      let list_valid : Array[Bool] = []
      let slot_def : Array[Int32] = []
      let kept_rep : Array[Int32] = []
      let kept_def : Array[Int32] = []
      let mut held = 0L
      for i, level in def_cur {
        let repetition = rep_cur[i]
        if repetition != 0 {
          kept_rep.push(repetition - 1)
          kept_def.push(level)
          if level == 0 {
            // A list whose first item is present.
            offsets.push(held)
            held = held + 1L
            list_valid.push(true)
            slot_def.push(level)
          } else if level > top {
            // Not visible at this depth: an outer layer's null or empty
            // list, kept for that layer.
            ignore(level)
          } else if level == null_level || level > upper_null {
            offsets.push(held)
            list_valid.push(false)
            slot_def.push(level)
          } else if level == empty_level {
            offsets.push(held)
            list_valid.push(true)
            slot_def.push(level)
          } else {
            // A list that starts with a null item.
            offsets.push(held)
            held = held + 1L
            list_valid.push(true)
            slot_def.push(level)
          }
        } else {
          held = held + 1L
        }
      }
      if offsets.is_empty() {
        offsets.push(0L)
      }
      offsets.push(held)
      layers.push({ kind, valid_level, slot_def, offsets, list_valid, })
      rep_cur = kept_rep
      def_cur = kept_def
    } else {
      // An entry is a slot of this layer when its definition level is one
      // of its run's — a null of a layer within is a slot, a null or an
      // empty list of a layer without is not.
      let slot_def : Array[Int32] = []
      for _, level in def_cur {
        if level <= run_tops[j] {
          slot_def.push(level)
        }
      }
      layers.push({
        kind,
        valid_level,
        slot_def,
        offsets: [0L],
        list_valid: [],
      })
    }
  }
  layers
}
