import {copyFile, cp, mkdir} from 'node:fs/promises';

const output = new URL('./dist/assets/', import.meta.url);
await mkdir(output, {recursive: true});

const reusedAssets = [
  'device-library.png',
  'phone-frame.png',
  'pasted-text.png',
  'android-screenshot.png',
  'android-recording.mp4',
];
await Promise.all([
  cp(new URL('./public/clips/', import.meta.url), new URL('clips/', output), {recursive: true}),
  ...reusedAssets.map((name) => copyFile(new URL(`../${name}`, import.meta.url), new URL(name, output))),
]);
