// Ranking selection primitives: a bounded max-heap top-k permutation over a
// total-order comparator (ties by input index, so the output equals the
// prefix of a stable sort), and an iterative median-of-three 3-way
// quickselect for order statistics over non-NaN `Double` values.

///|
/// Total order over row indices: the caller's comparator first, input index
/// ascending on equal keys — the tie order a stable sort gives.
fn index_total_cmp(
  a : Int32,
  b : Int32,
  cmp : (Int32, Int32) -> Int32,
) -> Int32 {
  let c = cmp(a, b)
  if c != 0 {
    c
  } else if a < b {
    -1
  } else if a > b {
    1
  } else {
    0
  }
}

///|
fn heap_swap(heap : Array[Int32], i : Int32, j : Int32) -> Unit {
  let t = heap.unsafe_get(i)
  heap.unsafe_set(i, heap.unsafe_get(j))
  heap.unsafe_set(j, t)
}

///|
/// Max-heap sift-up: the worst element among the kept top-`k` candidates
/// sits at the root.
fn heap_sift_up(
  heap : Array[Int32],
  pos : Int32,
  cmp : (Int32, Int32) -> Int32,
) -> Unit {
  let mut p = pos
  while p > 0 {
    let parent = (p - 1) / 2
    if index_total_cmp(heap.unsafe_get(p), heap.unsafe_get(parent), cmp) > 0 {
      heap_swap(heap, p, parent)
      p = parent
    } else {
      break
    }
  }
}

///|
fn heap_sift_down(
  heap : Array[Int32],
  pos : Int32,
  size : Int32,
  cmp : (Int32, Int32) -> Int32,
) -> Unit {
  let mut p = pos
  while true {
    let left = 2 * p + 1
    if left >= size {
      break
    }
    let right = left + 1
    let mut best = left
    if right < size &&
      index_total_cmp(heap.unsafe_get(right), heap.unsafe_get(left), cmp) > 0 {
      best = right
    }
    if index_total_cmp(heap.unsafe_get(best), heap.unsafe_get(p), cmp) > 0 {
      heap_swap(heap, best, p)
      p = best
    } else {
      break
    }
  }
}

///|
/// The row indices of the first `k` entries of the stable order defined by
/// `cmp` over `0..<n` — `O(n log k)` for small `k`, falling back to the
/// stable index merge sort when `k >= n` (which also saturates `k` to the
/// row count). `k <= 0` or `n <= 0` is empty.
pub fn stable_top_k_indices(
  n : Int32,
  k : Int32,
  cmp : (Int32, Int32) -> Int32,
) -> Array[Int32] {
  if n <= 0 || k <= 0 {
    return []
  }
  if k >= n {
    return stable_mergesort_indices(n, cmp)
  }
  let heap = Array::make(k, 0)
  let mut size = 0
  for i in 0..<n {
    if size < k {
      heap.unsafe_set(size, i)
      heap_sift_up(heap, size, cmp)
      size = size + 1
    } else if index_total_cmp(i, heap.unsafe_get(0), cmp) < 0 {
      heap.unsafe_set(0, i)
      heap_sift_down(heap, 0, size, cmp)
    }
  }
  let order = stable_mergesort_indices(k, (a, b) => {
    index_total_cmp(heap.unsafe_get(a), heap.unsafe_get(b), cmp)
  })
  let out = Array::make(k, 0)
  for j in 0..<k {
    out.unsafe_set(j, heap.unsafe_get(order.unsafe_get(j)))
  }
  out
}

///|
/// The `k`-th smallest value of `vals` (0-based), iteratively via 3-way
/// median-of-three quickselect. A `k` outside `[0, len)` answers `0.0` —
/// callers only ask for a position inside the collected window.
pub fn select_kth_double(vals : Array[Double], k : Int32) -> Double {
  let n = vals.length()
  if k < 0 || k >= n {
    return 0.0
  }
  let mut lo = 0
  let mut hi = n - 1
  // A deterministic LCG picks each pivot: the pivot value is any element,
  // so the selected order statistic is independent of the path; random
  // pivots avoid the quadratic path a fixed median-of-three takes on
  // block-run inputs.
  let mut rng : Int32 = n * 1103515245 + 12345
  while lo < hi {
    rng = rng * 1103515245 + 12345
    let span = hi - lo + 1
    let pivot_idx = lo + ((rng >> 1) & 0x7fffffff) % span
    let pivot = vals.unsafe_get(pivot_idx)
    // 3-way Dutch-national-flag partition around the median-of-three
    // pivot, with swaps inlined (a per-element helper call dominates
    // this loop on the managed backends).
    let mut lt = lo
    let mut i = lo
    let mut gt = hi
    while i <= gt {
      let v = vals.unsafe_get(i)
      if v < pivot {
        if lt != i {
          vals.unsafe_set(i, vals.unsafe_get(lt))
          vals.unsafe_set(lt, v)
        }
        lt = lt + 1
        i = i + 1
      } else if v > pivot {
        if i != gt {
          vals.unsafe_set(i, vals.unsafe_get(gt))
          vals.unsafe_set(gt, v)
        }
        gt = gt - 1
      } else {
        i = i + 1
      }
    }
    if k < lt {
      hi = lt - 1
    } else if k > gt {
      lo = gt + 1
    } else {
      return pivot
    }
  }
  vals.unsafe_get(lo)
}
