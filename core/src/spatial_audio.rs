//! Low-cost, generic binaural positioning at the voice engine's 48 kHz rate.
//! This models basic cues without a measured or personalized HRTF.

const SAMPLE_RATE: f32 = 48_000.0;
const HEAD_RADIUS_M: f32 = 0.0875;
const SOUND_SPEED_MPS: f32 = 343.0;
// The far ear's maximum Woodworth delay is about 32 samples at 48 kHz.
const DELAY_BUFFER: usize = 40;

#[derive(Clone, Copy)]
pub(super) struct Parameters {
    delay_samples: f32,
    rear_shading: f32,
    gains: [f32; 2],
    notch: Notch,
}

impl Parameters {
    pub(super) fn new(azimuth: f32, elevation: f32, distance: f32) -> Self {
        let (azimuth_sin, azimuth_cos) = azimuth.to_radians().sin_cos();
        let horizontal = elevation.to_radians().cos();
        let lateral = azimuth_sin * horizontal;
        let rear = (-azimuth_cos * horizontal).max(0.0);
        let delay_samples =
            HEAD_RADIUS_M * SAMPLE_RATE / SOUND_SPEED_MPS * (lateral.asin() + lateral);
        Self {
            delay_samples,
            rear_shading: rear * 0.65,
            gains: [
                (1.0 - 0.42 * lateral.max(0.0)) / distance,
                (1.0 - 0.42 * (-lateral).max(0.0)) / distance,
            ],
            // A generic pinna notch moves upward in frequency with elevation.
            // Shift it toward lower frequencies for sources behind the listener.
            notch: Notch::at(8_000.0 + 40.0 * elevation - 1_200.0 * rear),
        }
    }
}

#[derive(Clone, Copy)]
struct Notch {
    b0: f32,
    a1: f32,
    a2: f32,
}

impl Notch {
    fn at(frequency: f32) -> Self {
        let omega = std::f32::consts::TAU * frequency / SAMPLE_RATE;
        let (sin, cos) = omega.sin_cos();
        let alpha = sin / 5.0; // Q = 2.5.
        let normalizer = 1.0 / (1.0 + alpha);
        Self {
            b0: normalizer,
            a1: -2.0 * cos * normalizer,
            a2: (1.0 - alpha) * normalizer,
        }
    }
}

pub(super) struct Stream {
    delay: [f32; DELAY_BUFFER],
    cursor: usize,
    notch_state: [f32; 2],
    rear_low_pass: f32,
}

impl Default for Stream {
    fn default() -> Self {
        Self {
            delay: [0.0; DELAY_BUFFER],
            cursor: 0,
            notch_state: [0.0; 2],
            rear_low_pass: 0.0,
        }
    }
}

impl Stream {
    pub(super) fn add_to(
        &mut self,
        samples: &[f32],
        output: &mut [f32],
        params: Parameters,
        gain: f32,
    ) {
        let delay = params.delay_samples.abs();
        let whole_delay = delay.floor() as usize;
        let fractional_delay = delay.fract();
        let far_ear = usize::from(params.delay_samples < 0.0);
        let ear_gain = params.gains.map(|level| gain * level);
        for (dst, pair) in output.chunks_exact_mut(2).zip(samples.chunks_exact(2)) {
            // A positioned member is a point source. Unpositioned speakers take
            // the existing stereo-preserving path in Playback::render.
            let sample = (pair[0] + pair[1]) * 0.5;
            let notch = params.notch;
            let filtered = notch.b0 * sample + self.notch_state[0];
            self.notch_state[0] = notch.a1 * (sample - filtered) + self.notch_state[1];
            self.notch_state[1] = notch.b0 * sample - notch.a2 * filtered;
            let mut mono = sample + 0.65 * (filtered - sample);
            // Shade the rear hemisphere with a one-pole low-pass around 3.4 kHz.
            self.rear_low_pass += 0.36 * (mono - self.rear_low_pass);
            mono += params.rear_shading * (self.rear_low_pass - mono);

            self.delay[self.cursor] = mono;
            let newer = (self.cursor + DELAY_BUFFER - whole_delay) % DELAY_BUFFER;
            let older = (newer + DELAY_BUFFER - 1) % DELAY_BUFFER;
            let far =
                self.delay[newer] + fractional_delay * (self.delay[older] - self.delay[newer]);
            self.cursor = (self.cursor + 1) % DELAY_BUFFER;
            dst[far_ear] += far * ear_gain[far_ear];
            dst[1 - far_ear] += mono * ear_gain[1 - far_ear];
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(params: Parameters, input: &[f32]) -> Vec<f32> {
        let mut output = vec![0.0; input.len()];
        Stream::default().add_to(input, &mut output, params, 1.0);
        output
    }

    #[test]
    fn lateral_sources_make_the_near_ear_earlier_and_louder() {
        let mut impulse = vec![0.0; 2 * 100];
        impulse[..2].fill(1.0);
        let right = render(Parameters::new(90.0, 0.0, 1.0), &impulse);
        let left = render(Parameters::new(-90.0, 0.0, 1.0), &impulse);
        let onset = right
            .chunks_exact(2)
            .position(|frame| frame[0] != 0.0)
            .unwrap();
        assert!((30..34).contains(&onset));
        assert_eq!(right[0], 0.0);
        assert!(right[1] > 0.5);
        for (right, left) in right.chunks_exact(2).zip(left.chunks_exact(2)) {
            assert_eq!(right[0], left[1]);
            assert_eq!(right[1], left[0]);
        }
        let near_peak = right
            .iter()
            .skip(1)
            .step_by(2)
            .map(|x| x.abs())
            .fold(0.0, f32::max);
        let far_peak = right.iter().step_by(2).map(|x| x.abs()).fold(0.0, f32::max);
        assert!(far_peak < near_peak);
    }

    #[test]
    fn distance_attenuates_both_ears() {
        let input = vec![0.5; 200];
        let near = render(Parameters::new(35.0, 0.0, 1.0), &input);
        let far = render(Parameters::new(35.0, 0.0, 4.0), &input);
        for (near, far) in near.iter().zip(far) {
            assert!((far * 4.0 - near).abs() < 1e-6);
        }
    }

    #[test]
    fn rear_shading_and_elevation_change_the_spectrum() {
        fn power(params: Parameters, frequency: f32) -> f32 {
            let input: Vec<_> = (0..4_800)
                .flat_map(|n| {
                    [0.5 * (n as f32 * std::f32::consts::TAU * frequency / SAMPLE_RATE).sin(); 2]
                })
                .collect();
            render(params, &input).iter().skip(960).map(|x| x * x).sum()
        }
        let rear = power(Parameters::new(180.0, 0.0, 1.0), 12_000.0);
        let front = power(Parameters::new(0.0, 0.0, 1.0), 12_000.0);
        assert!(rear < 0.6 * front);
        let below = power(Parameters::new(0.0, -45.0, 1.0), 6_200.0);
        let above = power(Parameters::new(0.0, 45.0, 1.0), 6_200.0);
        assert!(below < 0.3 * above);
    }
}
