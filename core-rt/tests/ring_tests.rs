use core_rt::{SpscAudioRing, DEFAULT_RAMP_FRAMES, DEFAULT_STEREO_SAMPLES};

#[test]
fn rejects_non_power_of_two_or_tiny_capacity() {
    assert!(SpscAudioRing::<0>::new(DEFAULT_RAMP_FRAMES).is_none());
    assert!(SpscAudioRing::<1>::new(DEFAULT_RAMP_FRAMES).is_none());
    assert!(SpscAudioRing::<6>::new(DEFAULT_RAMP_FRAMES).is_none());
    assert!(SpscAudioRing::<12>::new(DEFAULT_RAMP_FRAMES).is_none());
    assert!(SpscAudioRing::<8>::new(4).is_some());
    assert!(SpscAudioRing::<DEFAULT_STEREO_SAMPLES>::new(DEFAULT_RAMP_FRAMES).is_some());
}

#[test]
fn fifo_wraparound_and_capacity_enforcement() {
    let ring = SpscAudioRing::<8>::new(1).expect("valid ring");
    assert_eq!(ring.capacity_samples(), 8);
    assert_eq!(ring.capacity_frames(), 4);

    // Odd tail sample is ignored to preserve stereo frame alignment.
    let w1 = ring.write_interleaved(&[0.25, -0.25, 0.5, -0.5, 0.9]);
    assert_eq!(w1, 4);
    assert_eq!(ring.available_samples(), 4);

    // Partial write capped by remaining free slots.
    let w2 = ring.write_interleaved(&[0.1, 0.2, 0.3, 0.4, 0.5, 0.6]);
    assert_eq!(w2, 4);
    assert_eq!(ring.available_samples(), 8);

    // Full ring accepts zero.
    assert_eq!(ring.write_interleaved(&[0.7, 0.8]), 0);

    let mut out = [99.0_f32; 4];
    assert_eq!(ring.read_interleaved(&mut out), 4);
    assert_eq!(out, [0.25, -0.25, 0.5, -0.5]);

    // Wrap across end of buffer.
    assert_eq!(ring.write_interleaved(&[-0.75, 0.75, 0.6, -0.6]), 4);
    let mut out2 = [0.0_f32; 8];
    assert_eq!(ring.read_interleaved(&mut out2), 8);
    assert_eq!(out2, [0.1, 0.2, 0.3, 0.4, -0.75, 0.75, 0.6, -0.6]);
    assert_eq!(ring.available_samples(), 0);
}

#[test]
fn underrun_fills_silence_and_counts_underrun() {
    let ring = SpscAudioRing::<8>::new(1).expect("valid ring");
    assert_eq!(ring.write_interleaved(&[0.5, -0.5]), 2);

    let mut out = [1.0_f32; 6];
    let live = ring.read_interleaved(&mut out);
    assert_eq!(live, 2);
    assert_eq!(out, [0.5, -0.5, 0.0, 0.0, 0.0, 0.0]);
    assert_eq!(ring.underrun_count(), 1);

    let mut odd_out = [1.0_f32; 3];
    assert_eq!(ring.read_interleaved(&mut odd_out), 0);
    assert_eq!(odd_out, [0.0, 0.0, 0.0]);
    assert_eq!(ring.underrun_count(), 2);
}

#[test]
fn click_free_mute_and_gain_ramp() {
    let ring = SpscAudioRing::<16>::new(4).expect("valid ring");
    let ones = [1.0_f32; 16];
    assert_eq!(ring.write_interleaved(&ones), 16);

    ring.set_muted(true);
    let mut out = [0.0_f32; 12];
    assert_eq!(ring.read_interleaved(&mut out), 12);

    // Strictly monotonic ramp down over 4 frames (0.75, 0.50, 0.25, 0.0, 0.0, 0.0).
    let expected = [0.75, 0.75, 0.5, 0.5, 0.25, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
    for (actual, exp) in out.iter().zip(expected.iter()) {
        assert!((actual - exp).abs() < 1e-6, "expected {exp}, got {actual}");
    }

    // Peak meter tracks max abs output and resets on take_peak().
    let peak = ring.take_peak();
    assert!((peak - 0.75).abs() < 1e-6, "expected peak 0.75, got {peak}");
    assert_eq!(ring.take_peak(), 0.0);

    // Unmute ramps back up smoothly.
    ring.set_gain(0.8);
    ring.set_muted(false);
    assert_eq!(ring.write_interleaved(&ones[..8]), 8);
    let mut up = [0.0_f32; 8];
    assert_eq!(ring.read_interleaved(&mut up), 8);
    assert!(up[0] > 0.0 && up[0] < up[2] && up[2] < up[4] && up[4] < up[6]);
    assert!((up[6] - 0.8).abs() < 1e-6);
}

#[test]
fn sanitizes_nan_and_clamps_extremes() {
    let ring = SpscAudioRing::<8>::new(1).expect("valid ring");
    assert_eq!(
        ring.write_interleaved(&[f32::NAN, f32::INFINITY, 4.0, -4.0]),
        4
    );
    let mut out = [0.0_f32; 4];
    assert_eq!(ring.read_interleaved(&mut out), 4);
    assert_eq!(out, [0.0, 0.0, 1.0, -1.0]);
    assert_eq!(ring.take_peak(), 1.0);
}

#[test]
fn clear_discards_buffered_samples() {
    let ring = SpscAudioRing::<8>::new(1).expect("valid ring");
    assert_eq!(ring.write_interleaved(&[0.2, 0.3, 0.4, 0.5]), 4);
    ring.clear();
    assert_eq!(ring.available_samples(), 0);
}
