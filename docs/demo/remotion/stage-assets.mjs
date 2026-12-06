import {copyFile, cp, mkdir} from 'node:fs/promises';

const output = new URL('./dist/assets/', import.meta.url);
await mkdir(output, {recursive: true});

const screenshots = [
  'devices.png',
  'mirror-timer-ready.png',
  'mirror-timer-running-1.png',
  'mirror-timer-running-2.png',
  'mirror-timer-running-3.png',
  'mac-controls.png',
  'mirror-settings.png',
  'separate-app.png',
  'files-send.png',
  'app-browser.png',
];
await Promise.all([
  cp(new URL('./public/clips/', import.meta.url), new URL('clips/', output), {recursive: true}),
  ...screenshots.map((name) => copyFile(new URL(`../${name}`, import.meta.url), new URL(name, output))),
]);
