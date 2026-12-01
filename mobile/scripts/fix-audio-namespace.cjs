const fs = require('node:fs');
const path = require('node:path');
const android = path.join(path.dirname(require.resolve('@fugood/react-native-audio-pcm-stream/package.json')), 'android');
const namespace = 'com.imxiqi.rnliveaudiostream';
// Android Gradle Plugin 8 requires this legacy recorder to declare a namespace.
const gradlePath = path.join(android, 'build.gradle');
const gradle = fs.readFileSync(gradlePath, 'utf8');
if (!/^\s*namespace\s/m.test(gradle)) {
  const patched = gradle.replace('android {', `android {\n    namespace '${namespace}'`);
  if (patched === gradle) throw new Error('Cannot add the Android recorder namespace');
  fs.writeFileSync(gradlePath, patched);
}
const manifestPath = path.join(android, 'src/main/AndroidManifest.xml');
const manifest = fs.readFileSync(manifestPath, 'utf8');
const patched = manifest.replace(`\n          package="${namespace}"`, '');
if (manifest !== patched) fs.writeFileSync(manifestPath, patched);
