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
};

const scenes = {
  library: {
    title: 'Device Library',
    detail: 'Pick an Android device to mirror.',
    asset: 'device-library.png',
    duration: 3,
  },
  mirror: {
    title: 'Mirror Android',
    detail: 'Navigate the device from the Mac toolbar.',
    asset: 'clips/07-android-toolbar.mp4',
    start: 3.5,
    duration: 5,
  },
  settings: {
    title: 'Mirror Settings',
    detail: 'Choose how the mirrored device appears.',
    asset: 'clips/02-mirror-settings.mp4',
    start: 0.6,
    duration: 4,
  },
  frame: {
    title: 'Phone Frame',
    detail: 'Show a device frame with physical-style controls.',
    asset: 'phone-frame.png',
    duration: 2,
  },
  sendText: {
    title: 'Send Text',
    detail: 'Paste text from the Mac into the focused Android field.',
    asset: 'clips/04-copy-and-paste.mp4',
    start: 1.5,
    duration: 4.5,
  },
  pasted: {
    title: 'Pasted on Android',
    detail: 'The sample text appears in the Android note.',
    asset: 'pasted-text.png',
    duration: 2,
  },
  keyboard: {
    title: 'Mac keyboard',
    detail: 'Type directly into the Android app.',
    asset: 'clips/03-full-device-typing.mp4',
    start: 3.5,
    duration: 4,
  },
  pinyin: {
    title: 'Simplified Pinyin',
    detail: 'Compose on macOS and commit 中文 directly into the Android note.',
    asset: 'clips/09-mac-input-pinyin.mp4',
    start: 0.5,
    duration: 7.5,
  },
  browseApps: {
    title: 'Browse Apps',
    detail: 'Find an Android app and choose Separate Window.',
    asset: 'clips/05-app-browser.mp4',
    start: 0.8,
    duration: 3.5,
  },
  separateWindow: {
    title: 'Separate Window',
    detail: 'Open an Android app in its own Mac window when the device supports virtual displays.',
    asset: 'clips/05-separate-app.mp4',
    start: 1.8,
    duration: 3,
  },
  transfer: {
    title: 'Transfer Files',
    detail: 'Select a file on Android and choose Save to Mac.',
    asset: 'clips/06-transfer-files.mp4',
    start: 0,
    duration: 3,
  },
  saved: {
    title: 'Saved to Mac',
    detail: 'The transfer finishes and the file is ready to reveal in Finder.',
    asset: 'clips/06-file-saved.mp4',
    start: 0,
    duration: 2.5,
  },
  screenshot: {
    title: 'Save Screenshot',
    detail: 'amirror exported this PNG from the Android screen.',
    asset: 'android-screenshot.png',
    duration: 2,
  },
  recording: {
    title: 'Record Screen',
    detail: 'An excerpt from the MP4 recorded on Android through amirror.',
    asset: 'android-recording.mp4',
    start: 11.5,
    duration: 4,
  },
} satisfies Record<string, Scene>;

const walkthrough = Object.values(scenes);
const preview: Scene[] = [
  {...scenes.mirror, start: 5, duration: 2.5},
  {...scenes.pinyin, start: 5.5, duration: 2.5},
  {...scenes.separateWindow, duration: 2.5},
  {...scenes.transfer, duration: 2.5},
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
  const source = staticFile(scene.asset);

  return (
    <AbsoluteFill>
      <div style={{position: 'absolute', left: 64, top: 54, fontSize: 29, fontWeight: 700}}>
        amirror
      </div>
      <div style={{
        position: 'absolute', left: 64, top: 148, bottom: 140, width: 345,
        display: 'flex', flexDirection: 'column', justifyContent: 'center',
        transform: `translateY(${lift}px)`,
      }}>
        <div style={{width: 36, height: 4, background: '#a9a4ff', borderRadius: 2, marginBottom: 24}} />
        <h1 style={{fontSize: 62, lineHeight: 0.99, letterSpacing: -2.6, margin: '0 0 25px'}}>
          {scene.title}
        </h1>
        <p style={{fontSize: 25, lineHeight: 1.35, color: '#c9cfe4', margin: 0}}>{scene.detail}</p>
      </div>
      <div style={{
        position: 'absolute', inset: '42px 44px 42px 447px',
        border: '1px solid #3d4569', borderRadius: 26, background: '#202644',
        display: 'flex', justifyContent: 'center', alignItems: 'center', padding: 24,
      }}>
        {scene.start === undefined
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
