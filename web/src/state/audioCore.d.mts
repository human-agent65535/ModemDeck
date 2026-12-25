import type { AudioCoreModule } from './audioCore.ts'
declare function createAudioCore(options: { wasmBinary: ArrayBuffer; locateFile?: (name: string) => string; print?: (text: string) => void; printErr?: (text: string) => void }): Promise<AudioCoreModule>
export default createAudioCore
