import {copyFile, cp, mkdir} from 'node:fs/promises';

const output = new URL('./dist/assets/', import.meta.url);
await mkdir(output, {recursive: true});

const reusedAssets = [
  'device-library.png',
  'mac-controls.png',
  'mac-input-pinyin.png',
  'mirror-settings.png',
  'separate-app.png',
  'files-send.png',
  'handoff-adb.png',
  'handoff-helper.png',
  'handoff-restored.png',
];
await Promise.all([
  cp(new URL('./public/clips/', import.meta.url), new URL('clips/', output), {recursive: true}),
  ...reusedAssets.map((name) => copyFile(new URL(`../${name}`, import.meta.url), new URL(name, output))),
]);
