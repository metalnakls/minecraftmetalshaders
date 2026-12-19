#[cfg(target_os = "macos")]
use crate::scene_sky::{SceneLighting, SceneSky, luma, smoothstep};
#[cfg(target_os = "macos")]
use std::time::Instant;

use crate::{ExposureDimension, ExposureFrame};

#[cfg(target_os = "macos")]
#[repr(C)]
pub(crate) struct ExposureParams {
    pub(crate) reference: [f32; 4],
    pub(crate) config: [f32; 4],
    pub(crate) dt: f32,
}

#[cfg(target_os = "macos")]
#[derive(Clone, Copy, Default)]
pub(crate) struct ExposureState {
    last_frame: Option<(Instant, ExposureDimension)>,
    eye_exposure: f32,
    eye_sky: f32,
    midnight: Option<(f32, f32)>,
    snap: bool,
}

#[cfg(target_os = "macos")]
fn ground_light(sky: &SceneLighting) -> f32 {
    luma(sky.direct) * sky.direction[1].max(0.0) + luma(sky.ambient_up)
}

#[cfg(target_os = "macos")]
impl ExposureState {
    pub(crate) fn snap(&mut self) {
        self.snap = true;
    }

    pub(crate) fn update(&mut self, frame: ExposureFrame, now: Instant) -> ExposureParams {
        let (elapsed, dimension_changed) = self.last_frame.map_or((0.0, true), |(last, dim)| {
            (
                now.duration_since(last).as_secs_f32(),
                dim != frame.dimension,
            )
        });
        self.last_frame = Some((now, frame.dimension));
        let dt = elapsed.min(0.25);
        let snap = std::mem::take(&mut self.snap) || dimension_changed || elapsed > 1.0;
        let eye = frame.eye_sky.clamp(0.0, 1.0);
        if snap {
            self.eye_sky = eye;
        } else {
            self.eye_sky += (eye - self.eye_sky) * (1.0 - (-dt / 1.5).exp());
        }

        let rain = frame.rain.clamp(0.0, 1.0);
        let atmo = SceneSky::with_phase(
            frame.sun_angle_degrees,
            rain,
            frame.thunder,
            frame.moon_phase,
        );
        let sun_y = atmo.sun()[1];
        let min_ambient = 0.0025
            + 0.02 * frame.brightness.clamp(0.0, 1.0)
            + 0.25 * frame.night_vision.clamp(0.0, 1.0);
        let lighting = (frame.dimension == ExposureDimension::Overworld).then(|| atmo.lighting());
        let reference = match frame.dimension {
            ExposureDimension::Overworld => {
                // ShadeFrame.updateAtmosphere, Epic preset, with the game brightness and night vision.
                let eye_curve = eye / (4.0 - 3.0 * eye);
                let vision = frame.night_vision.clamp(0.0, 1.0);
                let scene = lighting.as_ref().unwrap().scene_luma * eye_curve
                    + 0.05 * (1.0 - eye_curve)
                    + min_ambient;
                let twilight =
                    (1.0 - smoothstep(0.02, 0.25, sun_y)) * smoothstep(-0.25, -0.05, sun_y);
                let target = (0.61 / scene.max(1e-4).sqrt()
                    * (1.0 + 1.5 * vision)
                    * (1.0 - 0.3 * rain)
                    * (1.0 - 0.25 * twilight))
                    .clamp(0.1, 1.6 * (1.0 + vision));
                if snap || self.eye_exposure <= 0.0 {
                    self.eye_exposure = target;
                } else {
                    let previous = self.eye_exposure.ln();
                    let weight = 1.0 - (-dt / 1.2).exp();
                    self.eye_exposure = (previous + (target.ln() - previous) * weight).exp();
                }
                self.eye_exposure
            }
            ExposureDimension::Nether => 0.86,
            ExposureDimension::End => 0.86 * 0.76,
        };
        let overworld = frame.dimension == ExposureDimension::Overworld;
        let outdoor = if overworld {
            smoothstep(0.0, 0.5, self.eye_sky)
        } else {
            0.0
        };
        let night = if overworld {
            1.0 - smoothstep(-10.0, -2.0, sun_y.asin().to_degrees())
        } else {
            0.0
        };
        // ShadeLook.pack bounds the End separately so its dark sky cannot
        // wash out the islands. Keep the Overworld cave and night limits.
        let meter_up = if frame.dimension == ExposureDimension::End {
            0.35
        } else {
            1.75 - (1.75 - 0.6) * night * outdoor
        };
        let metering = frame.metering.clamp(0.0, 1.0);
        let reference =
            reference * (frame.ev + frame.night_ev * night - 0.7 * rain * outdoor).exp2();
        let dark_ev = if let Some(sky) = lighting.as_ref()
            && outdoor > 0.0
            && frame.dark_adapt > 0.0
            && sun_y < 0.12
        {
            // Compare today's ground illumination with this phase's clear midnight.
            let (_, midnight) = self
                .midnight
                .filter(|&(phase, _)| phase == frame.moon_phase)
                .unwrap_or_else(|| {
                    let sky = SceneSky::with_phase(180.0, 0.0, 0.0, frame.moon_phase);
                    let entry = (frame.moon_phase, ground_light(&sky.lighting()));
                    self.midnight = Some(entry);
                    entry
                });
            let clear = (0.8 * (midnight + min_ambient)).max(0.0325);
            let storm = 0.0325 * (1.0 + 0.2 * frame.thunder.clamp(0.0, 1.0));
            let desired = (clear + (storm - clear) * rain) * frame.dark_adapt;
            let ground = ground_light(sky) + min_ambient;
            let night_reference = 1.6
                * (1.0 + frame.night_vision.clamp(0.0, 1.0))
                * (frame.ev + frame.night_ev).exp2();
            let meter_now = meter_up.min(metering * 4.0);
            let meter_night = (1.75 - (1.75 - 0.6) * outdoor).min(metering * 4.0);
            ((desired * night_reference / (reference * ground).max(1e-6)).log2() + meter_night
                - meter_now)
                .clamp(0.0, 3.0)
                * outdoor
        } else {
            0.0
        };
        ExposureParams {
            reference: [
                reference * dark_ev.exp2(),
                metering,
                0.30,
                u32::from(snap) as f32,
            ],
            config: [1.75, meter_up, 0.6 / frame.speed, 2.2 / frame.speed],
            dt,
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn cave_meter_retains_daytime_exposure_range_at_night() {
        let mut frame = ExposureFrame {
            sun_angle_degrees: 180.0,
            rain: 0.0,
            thunder: 0.0,
            eye_sky: 1.0,
            brightness: 0.0,
            night_vision: 0.0,
            moon_phase: 1.0,
            dimension: ExposureDimension::Overworld,
            speed: 1.0,
            night_ev: 0.0,
            dark_adapt: 1.0,
            ev: 0.0,
            metering: 0.55,
        };
        let now = Instant::now();
        let sky = ExposureState::default().update(frame, now);
        frame.rain = 1.0;
        frame.thunder = 1.0;
        let activated = ExposureState::default().update(frame, now);
        frame.dark_adapt = 0.0;
        let original = ExposureState::default().update(frame, now);
        assert!(activated.reference[0] > original.reference[0]);
        frame.rain = 0.0;
        frame.thunder = 0.0;
        frame.dark_adapt = 1.0;
        frame.eye_sky = 0.0;
        let cave = ExposureState::default().update(frame, now);
        frame.rain = 1.0;
        let storm_cave = ExposureState::default().update(frame, now);

        assert!((sky.config[1] - 0.6).abs() < 1e-6);
        assert_eq!(cave.config[1], 1.75);
        // The atmosphere itself still affects eye exposure, but this sealed room receives no sky.
        assert_eq!(storm_cave.config[1], cave.config[1]);
        let mut state = ExposureState::default();
        for (dimension, limit) in [
            (ExposureDimension::End, 0.35),
            (ExposureDimension::Nether, 1.75),
            (ExposureDimension::Overworld, 1.75),
        ] {
            frame.dimension = dimension;
            let params = state.update(frame, now);
            assert_eq!(params.config[1], limit);
            assert_eq!(params.reference[3], 1.0);
        }
        assert!(storm_cave.reference[0] / cave.reference[0] > 0.68);
    }
}
