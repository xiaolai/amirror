import React from 'react';
import {Video} from '@remotion/media';
import {
  AbsoluteFill,
  Composition,
  Img,
  Sequence,
  interpolate,
  registerRoot,
  staticFile,
  useCurrentFrame,
  useVideoConfig,
} from 'remotion';

const fps = 24;
const canvas = {width: 1280, height: 720};
const frames = (seconds: number) => Math.round(seconds * fps);

type Scene = {
  title: string;
  detail: string;
  asset: string;
  duration: number;
  start?: number;
  end?: {after: number; asset: string};
};

const scenes = {
  devices: {
    title: 'Open a mirror',
    detail: 'Use ↑ and ↓ to select a device. Press Return to open its mirror.',
    asset: 'device-library.png',
    duration: 5,
  },
  controls: {
    title: 'Mac Controls',
    detail: 'Press ⇧⌘K for volume, power, and keyboard controls.',
    asset: 'mac-controls.png',
    duration: 6,
  },
  pinyin: {
    title: 'Type with Pinyin',
    detail: 'Type zhongwen with macOS Simplified Pinyin. Press Space to commit 中文.',
    asset: 'clips/pinyin.mp4',
    start: 0.25,
    end: {after: 2.25, asset: 'mac-input-pinyin.png'},
    duration: 7.5,
  },
  settings: {
    title: 'Change mirror settings',
    detail: 'Apply and Reopen Mirror restarts the full-device mirror. Separate app windows stay open.',
    asset: 'mirror-settings.png',
    duration: 6,
  },
  separate: {
    title: 'Open an app window',
    detail: 'Choose Separate Window in Browse Apps to give an Android app its own Mac window.',
    asset: 'separate-app.png',
    duration: 5,
  },
  upload: {
    title: 'Send files',
    detail: 'In Transfer Files, open the Android folder and choose Send Files.',
    asset: 'files-send.png',
    duration: 5,
  },
  download: {
    title: 'Save to Mac',
    detail: 'Select an Android file. When it arrives, Show in Finder opens the destination.',
    asset: 'clips/files.mp4',
    start: 0.75,
    duration: 5.5,
  },
} satisfies Record<string, Scene>;

const walkthrough = Object.values(scenes);
const preview: Scene[] = [
  {...scenes.devices, duration: 2.5},
  {...scenes.controls, duration: 2.5},
  {...scenes.pinyin, asset: 'mac-input-pinyin.png', start: undefined, end: undefined, duration: 2.5},
  {...scenes.download, start: 2.8, duration: 2.5},
];

const enclosure: React.CSSProperties = {
  maxWidth: '100%',
  maxHeight: '100%',
  objectFit: 'contain',
  display: 'block',
  borderRadius: 12,
  boxShadow: '0 16px 44px #04071365',
};

function Chapter({scene}: {scene: Scene}) {
  const frame = useCurrentFrame();
  const lift = interpolate(frame, [0, 9], [10, 0], {extrapolateRight: 'clamp'});
  const endAsset = scene.end && frame >= frames(scene.end.after) ? scene.end.asset : undefined;
  const source = staticFile(endAsset ?? scene.asset);

  return (
    <AbsoluteFill>
      <div style={{position: 'absolute', left: 64, top: 54, fontSize: 29, fontWeight: 700}}>
        amirror 1.6.11
      </div>
      <div style={{
        position: 'absolute', left: 64, top: 148, bottom: 140, width: 345,
        display: 'flex', flexDirection: 'column', justifyContent: 'center',
        transform: `translateY(${lift}px)`,
      }}>
        <div style={{width: 36, height: 4, background: '#a9a4ff', borderRadius: 2, marginBottom: 24}} />
        <h1 style={{fontSize: 60, lineHeight: 0.99, letterSpacing: -2.6, margin: '0 0 25px'}}>
          {scene.title}
        </h1>
        <p style={{fontSize: 25, lineHeight: 1.35, color: '#c9cfe4', margin: 0}}>{scene.detail}</p>
      </div>
      <div style={{
        position: 'absolute', inset: '42px 44px 42px 447px',
        border: '1px solid #3d4569', borderRadius: 26, background: '#202644',
        display: 'flex', justifyContent: 'center', alignItems: 'center', padding: 24,
      }}>
        {scene.start === undefined || endAsset
          ? <Img src={source} style={enclosure} />
          : <Video src={source} trimBefore={frames(scene.start)} muted style={enclosure} />}
      </div>
    </AbsoluteFill>
  );
}

function Demo({chapters}: {chapters: Scene[]}) {
  const frame = useCurrentFrame();
  const {durationInFrames} = useVideoConfig();
  let from = 0;

  return (
    <AbsoluteFill style={{
      background: 'linear-gradient(135deg, #242141 0%, #13182b 56%, #101526 100%)',
      color: '#f8f8ff', fontFamily: 'Arial, PingFang SC, sans-serif',
    }}>
      {chapters.map((scene) => {
        const duration = frames(scene.duration);
        const start = from;
        from += duration;
        return (
          <Sequence key={scene.asset} name={scene.title} from={start} durationInFrames={duration}>
            <Chapter scene={scene} />
          </Sequence>
        );
      })}
      <div style={{position: 'absolute', bottom: 54, left: 64, width: 304, height: 3, background: '#454b68'}}>
        <div style={{width: `${100 * (frame + 1) / durationInFrames}%`, height: '100%', background: '#a9a4ff'}} />
      </div>
    </AbsoluteFill>
  );
}

function DemoCompositions() {
  return (
    <>
      <Composition id="AmirrorWalkthrough" component={Demo} defaultProps={{chapters: walkthrough}}
        durationInFrames={walkthrough.reduce((sum, scene) => sum + frames(scene.duration), 0)} fps={fps} {...canvas} />
      <Composition id="AmirrorPreview" component={Demo} defaultProps={{chapters: preview}}
        durationInFrames={preview.reduce((sum, scene) => sum + frames(scene.duration), 0)} fps={fps} {...canvas} />
    </>
  );
}

registerRoot(DemoCompositions);
