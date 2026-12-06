import React from 'react';
import {Video} from '@remotion/media';
import {
  AbsoluteFill, Composition, Img, Sequence, interpolate, registerRoot, staticFile,
  useCurrentFrame, useVideoConfig,
} from 'remotion';

const fps = 24;
const canvas = {width: 1280, height: 720};
const frames = (seconds: number) => Math.round(seconds * fps);

type Scene = {
  id: string;
  title: string;
  detail: string;
  duration: number;
  label?: string;
  options?: {title: string; detail: string}[];
  art: React.FC;
};

const windowStyle: React.CSSProperties = {
  display: 'block',
  maxWidth: '100%',
  maxHeight: '100%',
  objectFit: 'contain',
  borderRadius: 10,
  boxShadow: '0 22px 54px #06101880',
};

function Shot({asset, height, width}: {asset: string; height?: number; width?: number}) {
  return <Img src={staticFile(asset)} style={{...windowStyle, height, width}} />;
}

function ProductHero({timer}: {timer: string}) {
  return (
    <div style={{display: 'flex', alignItems: 'center', gap: 24}}>
      <Shot asset="devices.png" width={428} />
      <Shot asset={timer} height={522} />
    </div>
  );
}

function TimerCountdown() {
  const elapsed = useCurrentFrame();
  const timerFrames = [
    [frames(0.5), 'mirror-timer-running-1.png'],
    [frames(1.5), 'mirror-timer-running-2.png'],
    [frames(2.5), 'mirror-timer-running-3.png'],
  ] as const;
  const timer = timerFrames.findLast(([start]) => elapsed >= start)?.[1] ?? 'mirror-timer-ready.png';
  return <ProductHero timer={timer} />;
}

function AppWindows() {
  const frame = useCurrentFrame();
  return frame < frames(1.75)
    ? <Shot asset="app-browser.png" width={610} />
    : <Shot asset="separate-app.png" width={650} />;
}

const intro: Scene = {
  id: 'intro',
  title: 'Android on your Mac',
  detail: 'Mirror your phone. Control it with the keyboard and trackpad you already use.',
  duration: 4,
  art: TimerCountdown,
};
const connect: Scene = {
  id: 'connect',
  title: 'Connect your device',
  detail: 'Choose your device in amirror and open its mirror.',
  duration: 7,
  options: [
    {title: 'amirror Helper · Wi-Fi', detail: 'Scan the Helper code and approve sharing.'},
    {title: 'ADB · USB or Wi-Fi', detail: 'Authorize USB or pair with Wireless debugging.'},
  ],
  art: () => <Shot asset="devices.png" width={650} />,
};
const control: Scene = {
  id: 'control',
  title: 'Control your phone',
  detail: 'Use Back, Home, and Recent Apps. Press ⇧⌘K for Mac Controls, including volume and power.',
  duration: 5,
  art: () => (
    <div style={{display: 'flex', alignItems: 'center', gap: 26}}>
      <Video src={staticFile('clips/navigation.mp4')} muted style={{...windowStyle, height: 535}} />
      <Shot asset="mac-controls.png" width={260} />
    </div>
  ),
};
const type: Scene = {
  id: 'type',
  label: 'ADB',
  title: 'Type with your Mac',
  detail: 'Use your usual input method. Here, Pinyin turns zhongwen into 中文 in an Android text field.',
  duration: 6,
  art: () => <Video src={staticFile('clips/pinyin.mp4')} muted style={{...windowStyle, height: 545}} />,
};
const apps: Scene = {
  id: 'apps',
  label: 'ADB',
  title: 'Give an app its own window',
  detail: 'Browse installed apps and choose Separate Window on a compatible device.',
  duration: 5,
  art: AppWindows,
};
const send: Scene = {
  id: 'send',
  label: 'ADB',
  title: 'Send files to Android',
  detail: 'Open Transfer Files and choose where the files should go.',
  duration: 4,
  art: () => <Shot asset="files-send.png" width={650} />,
};
const save: Scene = {
  id: 'save',
  label: 'ADB',
  title: 'Save files to your Mac',
  detail: 'Select an Android file, save it, then use Show in Finder to open the destination.',
  duration: 5,
  art: () => <Video src={staticFile('clips/files.mp4')} trimBefore={frames(0.25)} muted style={{...windowStyle, width: 650}} />,
};
const settings: Scene = {
  id: 'settings',
  label: 'ADB',
  title: 'Set up each mirror',
  detail: 'Choose the display, frame, and video quality. From device actions, take a screenshot or record the screen.',
  duration: 6,
  art: () => <Shot asset="mirror-settings.png" width={610} />,
};
const end: Scene = {
  id: 'end',
  title: 'amirror',
  detail: 'Get it for macOS 14 or later.',
  duration: 4,
  options: [{title: 'github.com/xiaolai/amirror', detail: 'Signed download and Homebrew install'}],
  art: () => <ProductHero timer="mirror-timer-running-1.png" />,
};

const walkthrough = [intro, connect, control, type, apps, send, save, settings, end];
const preview = [
  {...intro, duration: 3},
  {...connect, detail: 'Use Helper over Wi-Fi, or connect with ADB over USB or Wi-Fi.', options: undefined, duration: 3},
  {...type, detail: 'Type in Android with macOS Pinyin.', duration: 3},
  {...apps, detail: 'Open compatible Android apps alongside your Mac apps.', duration: 3},
  {...save, detail: 'Move files between Android and Finder.', duration: 3},
];

function Chapter({scene}: {scene: Scene}) {
  const frame = useCurrentFrame();
  const entrance = interpolate(frame, [0, 11], [12, 0], {extrapolateRight: 'clamp'});
  const Art = scene.art;
  return (
    <AbsoluteFill>
      <div style={{position: 'absolute', inset: '50px 65px auto', display: 'flex', alignItems: 'center', gap: 14}}>
        {scene.id !== 'end' && <span style={{fontWeight: 700, fontSize: 22, letterSpacing: 0.3}}>amirror</span>}
        {scene.label && <span style={{color: '#9ddacc', fontSize: 19}}>{scene.label}</span>}
      </div>
      <div style={{
        position: 'absolute', left: 65, top: 115, bottom: 92, width: 415,
        display: 'flex', flexDirection: 'column', justifyContent: 'center',
        transform: `translateY(${entrance}px)`,
      }}>
        <h1 style={{fontSize: 61, lineHeight: 1.02, letterSpacing: -2.8, margin: '0 0 24px', textWrap: 'balance'}}>
          {scene.title}
        </h1>
        <p style={{fontSize: 26, lineHeight: 1.35, color: '#c2d4dc', margin: 0, textWrap: 'pretty'}}>
          {scene.detail}
        </p>
        {scene.options && (
          <div style={{display: 'grid', gap: 17, marginTop: 28}}>
            {scene.options.map((option) => (
              <div key={option.title} style={{borderLeft: '2px solid #83dfcb', paddingLeft: 14}}>
                <div style={{fontSize: 23, fontWeight: 700, marginBottom: 4}}>{option.title}</div>
                <div style={{fontSize: 20, lineHeight: 1.25, color: '#c2d4dc'}}>{option.detail}</div>
              </div>
            ))}
          </div>
        )}
      </div>
      <div style={{
        position: 'absolute', inset: '52px 62px 76px 515px',
        display: 'flex', justifyContent: 'center', alignItems: 'center',
        transform: `translateY(${entrance / 2}px)`,
      }}>
        <Art />
      </div>
    </AbsoluteFill>
  );
}

function Demo({variant}: {variant: "walkthrough" | "preview"}) {
  const chapters = variant === "walkthrough" ? walkthrough : preview;
  const frame = useCurrentFrame();
  const {durationInFrames} = useVideoConfig();
  let from = 0;
  return (
    <AbsoluteFill style={{
      background: 'radial-gradient(ellipse at 77% 46%, #234f56 0%, #132e3b 44%, #0d202b 74%)',
      color: '#f6fbfc', fontFamily: 'Arial, PingFang SC, sans-serif',
    }}>
      {chapters.map((scene) => {
        const duration = frames(scene.duration);
        const start = from;
        from += duration;
        return (
          <Sequence key={scene.id} name={scene.title} from={start} durationInFrames={duration}>
            <Chapter scene={scene} />
          </Sequence>
        );
      })}
      <div style={{position: 'absolute', bottom: 46, left: 65, right: 65, height: 2, background: '#44626b'}}>
        <div style={{width: `${100 * (frame + 1) / durationInFrames}%`, height: '100%', background: '#83dfcb'}} />
      </div>
    </AbsoluteFill>
  );
}

function DemoCompositions() {
  return (
    <>
      <Composition id="AmirrorWalkthrough" component={Demo} defaultProps={{variant: "walkthrough"}}
        durationInFrames={walkthrough.reduce((sum, scene) => sum + frames(scene.duration), 0)} fps={fps} {...canvas} />
      <Composition id="AmirrorPreview" component={Demo} defaultProps={{variant: "preview"}}
        durationInFrames={preview.reduce((sum, scene) => sum + frames(scene.duration), 0)} fps={fps} {...canvas} />
    </>
  );
}

registerRoot(DemoCompositions);
