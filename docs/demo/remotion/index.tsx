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

type SceneCopy = {
  title: string;
  detail: string;
  duration: number;
};

type CaptureScene = SceneCopy & {
  asset: string;
  start?: number;
  end?: {after: number; asset: string};
};

type IllustrationScene = SceneCopy & {
  illustration: string;
  steps: {label: string; action: string}[];
};

type HandoffScene = SceneCopy & {
  stages: {label: string; asset: string; action: string}[];
};

type Scene = CaptureScene | IllustrationScene | HandoffScene;

const handoff: HandoffScene = {
  title: 'Switch in the same window',
  detail: 'Keep your mirror in place as you switch between ADB and Android Helper.',
  stages: [
    {label: 'ADB mirror', asset: 'handoff-adb.png', action: 'Choose Use Android Helper… from the device’s actions.'},
    {label: 'Android Helper', asset: 'handoff-helper.png', action: 'Scan the code on the same phone and approve sharing.'},
    {label: 'Back on ADB', asset: 'handoff-restored.png', action: 'Connect and authorize ADB, then choose Switch to ADB in Mac Controls.'},
  ],
  duration: 9,
};

const setup = {
  pair: {
    title: 'Mirror without ADB',
    detail: 'Install the matching Helper APK on Android 10 or later. Use the same local network on your phone and Mac.',
    illustration: 'Pair amirror Helper',
    steps: [
      {label: 'In amirror on the Mac', action: 'Connect with Android Helper… → Show Pairing Code'},
      {label: 'In amirror Helper on Android', action: 'Scan pairing code'},
    ],
    duration: 6,
  },
  codes: {
    title: 'Choose the right QR code',
    detail: 'Use the scanner for the connection you chose on the Mac.',
    illustration: 'Two ways to pair',
    steps: [
      {label: 'Helper pairing code', action: 'Scan in the amirror Helper app'},
      {label: 'Wireless debugging QR', action: 'Scan in Android Settings → Wireless debugging'},
    ],
    duration: 6,
  },
  share: {
    title: 'Approve sharing on Android',
    detail: 'Approve screen sharing for each session. Choose the entire screen if you want to use remote controls.',
    illustration: 'Optional remote controls',
    steps: [
      {label: 'In Android Accessibility settings', action: 'Enable amirror remote controls'},
      {label: 'In amirror Helper', action: 'Allow controls for this session'},
    ],
    duration: 6,
  },
  update: {
    title: 'Update from the menu bar',
    detail: 'Homebrew installations can update from inside amirror.',
    illustration: 'Update a Homebrew installation',
    steps: [
      {label: 'amirror menu', action: 'Check for Updates…'},
      {label: 'Update window', action: 'Install Update → Relaunch'},
    ],
    duration: 6,
  },
} satisfies Record<string, IllustrationScene>;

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
} satisfies Record<string, CaptureScene>;

const walkthrough = [handoff, ...Object.values(setup), ...Object.values(scenes)];
const preview: Scene[] = [
  handoff,
  {...setup.pair, duration: 4},
];

const enclosure: React.CSSProperties = {
  maxWidth: '100%',
  maxHeight: '100%',
  objectFit: 'contain',
  display: 'block',
  borderRadius: 12,
  boxShadow: '0 16px 44px #04071365',
};

function Illustration({scene}: {scene: IllustrationScene}) {
  return (
    <div style={{width: '100%', padding: '0 24px'}}>
      <div style={{color: '#c0bcff', fontSize: 21, marginBottom: 16}}>Setup illustration</div>
      <h2 style={{fontSize: 39, lineHeight: 1.1, letterSpacing: -0.9, margin: '0 0 34px'}}>
        {scene.illustration}
      </h2>
      <div style={{display: 'grid', gap: 14}}>
        {scene.steps.map(({label, action}) => (
          <div key={label} style={{padding: '18px 23px 20px', borderRadius: 15, background: '#151a31', border: '1px solid #434a71'}}>
            <div style={{fontSize: 20, lineHeight: 1.2, color: '#c0bcff', marginBottom: 9}}>{label}</div>
            <div style={{fontSize: 29, lineHeight: 1.15, fontWeight: 700}}>{action}</div>
          </div>
        ))}
      </div>
    </div>
  );
}

function Capture({scene}: {scene: CaptureScene}) {
  const frame = useCurrentFrame();
  const endAsset = scene.end && frame >= frames(scene.end.after) ? scene.end.asset : undefined;
  const source = staticFile(endAsset ?? scene.asset);
  return scene.start === undefined || endAsset
    ? <Img src={source} alt={scene.title} style={enclosure} />
    : <Video src={source} trimBefore={frames(scene.start)} muted style={enclosure} />;
}

function Handoff({scene}: {scene: HandoffScene}) {
  const frame = useCurrentFrame();
  const active = Math.min(scene.stages.length - 1, Math.floor(frame * scene.stages.length / frames(scene.duration)));
  return (
    <div style={{width: '100%', display: 'grid', gap: 24}}>
      <div style={{display: 'grid', gridTemplateColumns: 'repeat(3, minmax(0, 1fr))', gap: 12}}>
        {scene.stages.map(({label, asset}, index) => (
          <div key={asset} style={{display: 'grid', justifyItems: 'center', gap: 12}}>
            <div style={{fontSize: 23, fontWeight: 700, color: index === active ? '#fff' : '#c9cfe4'}}>{label}</div>
            <Img src={staticFile(asset)} alt="" style={{...enclosure, width: '100%', outline: index === active ? '3px solid #a9a4ff' : undefined}} />
          </div>
        ))}
      </div>
      <div style={{fontSize: 25, lineHeight: 1.25, minHeight: 63, textAlign: 'center'}}>{scene.stages[active].action}</div>
    </div>
  );
}

function Chapter({scene}: {scene: Scene}) {
  const frame = useCurrentFrame();
  const lift = interpolate(frame, [0, 9], [10, 0], {extrapolateRight: 'clamp'});
  const isIllustration = 'illustration' in scene;
  const isHandoff = 'stages' in scene;

  return (
    <AbsoluteFill>
      <div style={{position: 'absolute', left: 64, top: 54, fontSize: 29, fontWeight: 700}}>
        {isIllustration || isHandoff ? 'amirror 1.7.1' : 'amirror · ADB workflow'}
        {!isIllustration && !isHandoff && <div style={{fontSize: 17, fontWeight: 400, color: '#c9cfe4', marginTop: 8}}>Captured in amirror 1.6.11</div>}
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
        {isIllustration ? <Illustration scene={scene} /> : isHandoff ? <Handoff scene={scene} /> : <Capture scene={scene} />}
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
          <Sequence key={scene.title} name={scene.title} from={start} durationInFrames={duration}>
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
