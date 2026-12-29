// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! Web Audio's inverse real FFT, as Chrome 155 computes it: a port of
//! Blink's `RustFft` (third_party/blink/renderer/platform/audio/rustfft_ffi.rs,
//! Copyright 2026 The Chromium Authors, BSD license), even sizes only.
//! PeriodicWave builds its band-limited tables with it, and an audio
//! fingerprint hashes the oscillator samples those tables give.

use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};
use std::sync::Arc;

pub struct InverseFft {
    fft: Arc<dyn Fft<f32>>,
    complex_data: Vec<Complex<f32>>,
    scratch: Vec<Complex<f32>>,
    twiddles: Vec<Complex<f32>>,
    half_size: usize,
    limit: usize,
    middle_index: Option<usize>,
    scale: f32,
}

impl InverseFft {
    fn new(size: usize) -> InverseFft {
        let half_size = size / 2;
        let fft = FftPlanner::new().plan_fft_inverse(half_size);
        let scratch = vec![Complex::new(0.0, 0.0); fft.get_inplace_scratch_len()];
        let twiddles = (0..half_size)
            .map(|k| {
                let angle = -2.0 * std::f64::consts::PI * (k as f64) / (size as f64);
                let (sin, cos) = angle.sin_cos();
                Complex::new((0.5 * cos) as f32, (0.5 * sin) as f32)
            })
            .collect();
        InverseFft {
            fft,
            complex_data: vec![Complex::new(0.0, 0.0); half_size],
            scratch,
            twiddles,
            half_size,
            limit: (half_size - 1) / 2,
            middle_index: if half_size % 2 == 0 {
                Some(half_size / 2)
            } else {
                None
            },
            scale: 1.0 / (half_size as f32),
        }
    }

    // `prepare_inverse_fft_even`, then the complex inverse and the scale.
    fn run(&mut self, real_data: &[f32], imag_data: &[f32], data: &mut [f32]) {
        let half_size = self.half_size;
        let z = &mut self.complex_data;
        z[0] = Complex::new(
            0.5 * (real_data[0] + imag_data[0]),
            0.5 * (real_data[0] - imag_data[0]),
        );
        for k in 1..=self.limit {
            let r_k = real_data[k];
            let i_k = imag_data[k];
            let r_mk = real_data[half_size - k];
            let i_mk = imag_data[half_size - k];
            let x_k = Complex::new(r_k, i_k);
            let x_mk_conj = Complex::new(r_mk, -i_mk);
            let f_even = (x_k + x_mk_conj) * 0.5;
            let x_diff = x_k - x_mk_conj;
            let f_odd = self.twiddles[k].conj() * x_diff;
            let i_f_odd = Complex::new(-f_odd.im, f_odd.re);
            z[k] = f_even + i_f_odd;
            z[half_size - k] = (f_even - i_f_odd).conj();
        }
        if let Some(k) = self.middle_index {
            z[k] = Complex::new(real_data[k], -imag_data[k]);
        }
        self.fft.process_with_scratch(z, &mut self.scratch);
        for (i, c) in z.iter().enumerate() {
            data[2 * i] = c.re * self.scale;
            data[2 * i + 1] = c.im * self.scale;
        }
    }
}

/// An inverse FFT of `size` points (even, at least 4), or null.
#[no_mangle]
pub extern "C" fn lp_webaudio_inverse_fft_new(size: usize) -> *mut InverseFft {
    if size < 4 || size % 2 != 0 {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(InverseFft::new(size)))
}

/// # Safety
/// `fft` comes from `lp_webaudio_inverse_fft_new` and isn't used afterwards.
#[no_mangle]
pub unsafe extern "C" fn lp_webaudio_inverse_fft_free(fft: *mut InverseFft) {
    if !fft.is_null() {
        drop(Box::from_raw(fft));
    }
}

/// Blink's `FFTFrame::DoInverseFFT`: `real` and `imag` hold `size / 2` bins
/// (imag[0] is the packed Nyquist), `out` gets `size` samples.
///
/// # Safety
/// The pointers are valid for those lengths.
#[no_mangle]
pub unsafe extern "C" fn lp_webaudio_inverse_fft(
    fft: *mut InverseFft,
    real: *const f32,
    imag: *const f32,
    out: *mut f32,
) {
    let fft = &mut *fft;
    let half_size = fft.half_size;
    let real = std::slice::from_raw_parts(real, half_size);
    let imag = std::slice::from_raw_parts(imag, half_size);
    let out = std::slice::from_raw_parts_mut(out, 2 * half_size);
    fft.run(real, imag, out);
}

/// The kernels rustfft's planner picks on this CPU, which decide the last
/// bits of every table: 2 AVX with FMA, 1 SSE4.1, 0 any other.
#[no_mangle]
pub extern "C" fn lp_webaudio_fft_kernels() -> u8 {
    #[cfg(target_arch = "x86_64")]
    {
        if is_x86_feature_detected!("avx") && is_x86_feature_detected!("fma") {
            return 2;
        }
        if is_x86_feature_detected!("sse4.1") {
            return 1;
        }
    }
    0
}
