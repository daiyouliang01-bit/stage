//! Zero-dependency deterministic Property-Based Testing (PBT) engine with automatic
//! minimal counterexample shrinking (offline-safe, works across macOS/Linux/Windows).

use std::fmt::Debug;

/// Fast, deterministic SplitMix64 PRNG for reproducible property testing.
#[derive(Debug, Clone)]
pub struct Rng {
    state: u64,
}

impl Rng {
    pub const fn new(seed: u64) -> Self {
        Self { state: seed }
    }

    #[inline]
    pub fn next_u64(&mut self) -> u64 {
        self.state = self.state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    #[inline]
    pub fn next_bool(&mut self) -> bool {
        (self.next_u64() & 1) == 1
    }

    #[inline]
    pub fn gen_range_usize(&mut self, lo: usize, hi_exclusive: usize) -> usize {
        if hi_exclusive <= lo {
            return lo;
        }
        lo + (self.next_u64() as usize) % (hi_exclusive - lo)
    }

    #[inline]
    pub fn gen_range_i64(&mut self, lo: i64, hi_inclusive: i64) -> i64 {
        if hi_inclusive <= lo {
            return lo;
        }
        let span = (hi_inclusive as i128 - lo as i128 + 1) as u128;
        let offset = (self.next_u64() as u128) % span;
        (lo as i128 + offset as i128) as i64
    }

    #[inline]
    pub fn gen_f64_unit(&mut self) -> f64 {
        // Uniform in [0.0, 1.0)
        ((self.next_u64() >> 11) as f64) * (1.0 / ((1u64 << 53) as f64))
    }

    #[inline]
    pub fn gen_f64_range(&mut self, lo: f64, hi: f64) -> f64 {
        if hi <= lo {
            return lo;
        }
        lo + self.gen_f64_unit() * (hi - lo)
    }

    /// Generates adversarial floats including normal range, boundaries, zero, negative, NaN, and Inf.
    pub fn gen_adversarial_f64(&mut self, lo: f64, hi: f64) -> f64 {
        match self.gen_range_usize(0, 20) {
            0 => f64::NAN,
            1 => f64::INFINITY,
            2 => f64::NEG_INFINITY,
            3 => 0.0,
            4 => -0.0,
            5 => lo,
            6 => hi,
            7 => -1.0,
            8 => 1e12,
            _ => self.gen_f64_range(lo, hi),
        }
    }

    /// Generates an arbitrary UTF-8 string containing ASCII, CJK, emoji, and edge punctuation.
    pub fn gen_unicode_string(&mut self, max_len: usize) -> String {
        const ALPHABET: &[char] = &[
            'a', 'b', 'c', 'Z', '0', '9', '-', '_', '.', ' ', '/', ':', '@',
            '中', '文', '微', '信', '窗', '🚀', '🎉', '✨', '\r', '\t',
        ];
        let len = self.gen_range_usize(0, max_len + 1);
        let mut s = String::with_capacity(len * 2);
        for _ in 0..len {
            let idx = self.gen_range_usize(0, ALPHABET.len());
            s.push(ALPHABET[idx]);
        }
        s
    }

    /// Generates arbitrary raw bytes (including malformed UTF-8 sequences and newlines).
    pub fn gen_bytes(&mut self, max_len: usize) -> Vec<u8> {
        let len = self.gen_range_usize(0, max_len + 1);
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            let b = match self.gen_range_usize(0, 12) {
                0 => b'\n',
                1 => b'\r',
                2 => 0xE4, // partial 3-byte UTF-8 lead
                3 => 0xB8, // continuation byte
                4 => 0xF0, // partial 4-byte emoji lead
                5 => 0x9F,
                _ => (self.next_u64() & 0xFF) as u8,
            };
            out.push(b);
        }
        out
    }
}

/// Shrinks an `f64` toward `0.0` and nearby integer values.
pub fn shrink_f64(v: f64) -> Vec<f64> {
    if !v.is_finite() {
        return vec![0.0, 1.0, -1.0];
    }
    if v == 0.0 {
        return Vec::new();
    }
    let mut out = vec![0.0];
    let trunc = v.trunc();
    if trunc != v {
        out.push(trunc);
    }
    let half = v * 0.5;
    if half != v && half.is_finite() {
        out.push(half);
    }
    if v < 0.0 {
        out.push(-v);
    }
    out
}

/// Shrinks a `Vec<T>` by halving, dropping single elements, and shrinking individual items.
pub fn shrink_vec<T: Clone>(
    items: &[T],
    shrink_item: impl Fn(&T) -> Vec<T>,
) -> Vec<Vec<T>> {
    let mut out = Vec::new();
    if items.is_empty() {
        return out;
    }
    out.push(Vec::new());
    if items.len() > 1 {
        let mid = items.len() / 2;
        out.push(items[..mid].to_vec());
        out.push(items[mid..].to_vec());
    }
    for i in 0..items.len() {
        let mut without = Vec::with_capacity(items.len() - 1);
        without.extend_from_slice(&items[..i]);
        without.extend_from_slice(&items[i + 1..]);
        out.push(without);
    }
    for (i, item) in items.iter().enumerate() {
        for cand in shrink_item(item) {
            let mut next = items.to_vec();
            next[i] = cand;
            out.push(next);
        }
    }
    out
}

/// Runs `cases` randomized property tests with deterministic `seed`.
/// On failure, greedily shrinks the counterexample up to 256 shrink steps and panics with
/// both the original and minimal failing counterexample.
pub fn check_property<T, G, S, P>(
    name: &str,
    cases: usize,
    seed: u64,
    mut gen: G,
    shrink: S,
    mut prop: P,
) where
    T: Debug + Clone,
    G: FnMut(&mut Rng) -> T,
    S: Fn(&T) -> Vec<T>,
    P: FnMut(&T) -> Result<(), String>,
{
    let mut rng = Rng::new(seed);
    for case_idx in 0..cases {
        let sample = gen(&mut rng);
        if let Err(initial_err) = prop(&sample) {
            let mut best = sample;
            let mut best_err = initial_err;
            let mut shrink_steps = 0usize;
            for _ in 0..256 {
                let mut improved = false;
                for cand in shrink(&best) {
                    if let Err(cand_err) = prop(&cand) {
                        best = cand;
                        best_err = cand_err;
                        shrink_steps += 1;
                        improved = true;
                        break;
                    }
                }
                if !improved {
                    break;
                }
            }
            panic!(
                "[PBT FAILED] property='{}' seed={} case={} shrink_steps={}\nminimal_counterexample={:?}\nreason={}",
                name, seed, case_idx, shrink_steps, best, best_err
            );
        }
    }
}
