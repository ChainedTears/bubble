//! Systematic erasure code over GF(2^8), polynomial 0x11D, with Cauchy parity:
//! coefficient(parity i, data j) = 1 / ((k + i) xor j). Mirrors ReedSolomon.swift.
pub const MAX_SHARDS: usize = 255;

const fn tables() -> ([u8; 510], [usize; 256]) {
    let (mut exp, mut log) = ([0u8; 510], [0usize; 256]);
    let (mut x, mut i) = (1usize, 0);
    while i < 255 {
        exp[i] = x as u8;
        exp[i + 255] = x as u8;
        log[x] = i;
        x <<= 1;
        if x & 0x100 != 0 {
            x ^= 0x11D;
        }
        i += 1;
    }
    (exp, log)
}
static TABLES: ([u8; 510], [usize; 256]) = tables();

fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 { 0 } else { TABLES.0[TABLES.1[a as usize] + TABLES.1[b as usize]] }
}

fn inverse(a: u8) -> u8 {
    TABLES.0[255 - TABLES.1[a as usize]]
}

fn coefficient(parity: usize, data: usize, k: usize) -> u8 {
    inverse(((k + parity) ^ data) as u8)
}

fn add_scaled(out: &mut [u8], input: &[u8], c: u8) {
    if c == 0 {
        return;
    }
    let row: [u8; 256] = std::array::from_fn(|v| mul(c, v as u8));
    for (o, i) in out.iter_mut().zip(input) {
        *o ^= row[*i as usize];
    }
}

/// All data shards must have the same length.
pub fn parity(data: &[impl AsRef<[u8]>], m: usize) -> Vec<Vec<u8>> {
    let k = data.len();
    assert!(k > 0 && k + m <= MAX_SHARDS);
    (0..m).map(|i| {
        let mut out = vec![0; data[0].as_ref().len()];
        for (j, shard) in data.iter().enumerate() {
            add_scaled(&mut out, shard.as_ref(), coefficient(i, j, k));
        }
        out
    }).collect()
}

/// `shards` is k data shards then parity, None where lost. Returns the data
/// shards, or None if too few arrived.
pub fn recover(mut shards: Vec<Option<Vec<u8>>>, k: usize) -> Option<Vec<Vec<u8>>> {
    if k == 0 || shards.len() < k || shards.len() > MAX_SHARDS {
        return None;
    }
    let missing: Vec<usize> = (0..k).filter(|&j| shards[j].is_none()).collect();
    let n = missing.len();
    let rows: Vec<usize> =
        (0..shards.len() - k).filter(|&r| shards[k + r].is_some()).take(n).collect();
    if rows.len() < n {
        return None;
    }
    let mut rhs: Vec<Vec<u8>> = rows.iter().map(|&r| shards[k + r].clone().unwrap()).collect();
    let mut matrix: Vec<Vec<u8>> =
        rows.iter().map(|&r| missing.iter().map(|&j| coefficient(r, j, k)).collect()).collect();
    for (e, &r) in rows.iter().enumerate() {
        for j in 0..k {
            if let Some(d) = &shards[j] {
                add_scaled(&mut rhs[e], d, coefficient(r, j, k));
            }
        }
    }
    for col in 0..n {
        let pivot = (col..n).find(|&r| matrix[r][col] != 0)?;
        matrix.swap(col, pivot);
        rhs.swap(col, pivot);
        let inv = inverse(matrix[col][col]);
        matrix[col].iter_mut().chain(rhs[col].iter_mut()).for_each(|v| *v = mul(*v, inv));
        let (pivot_row, pivot_rhs) = (matrix[col].clone(), rhs[col].clone());
        for row in (0..n).filter(|&r| r != col) {
            let f = matrix[row][col];
            add_scaled(&mut matrix[row], &pivot_row, f);
            add_scaled(&mut rhs[row], &pivot_rhs, f);
        }
    }
    for (j, value) in missing.into_iter().zip(rhs) {
        shards[j] = Some(value);
    }
    shards.truncate(k);
    shards.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_swift() {
        let data: Vec<Vec<u8>> = (0..5).map(|i| (0..8).map(|b| i * 16 + b).collect()).collect();
        assert_eq!(parity(&data, 3).concat(), crate::media::tests::vector("fec_k5_m3"));
    }

    #[test]
    fn every_loss_pattern() {
        let (k, m) = (5, 3);
        let data: Vec<Vec<u8>> = (0..k as u8).map(|i| (0..17).map(|b| i * 31 + b * 7).collect()).collect();
        let all: Vec<_> = data.iter().cloned().chain(parity(&data, m)).collect();
        for mask in 0u32..1 << (k + m) {
            let shards = all.iter().enumerate().map(|(i, s)| (mask >> i & 1 == 0).then(|| s.clone())).collect();
            let result = recover(shards, k);
            if mask.count_ones() as usize <= m {
                assert_eq!(result.as_ref(), Some(&data));
            } else if mask & 31 != 0 {
                assert_eq!(result, None);
            }
        }
    }
}
