// Camera frame decoding for browsers without a native BarcodeDetector (Safari
// on iPhone and iPad, Firefox): ZXing-C++ compiled to WebAssembly (zxing-wasm).
// It is several times faster than the JavaScript port of ZXing and reads
// small, tilted or rotated DataMatrix codes (DigiKey and Mouser bags) that
// the port misses.
//
// The .wasm file is bundled by Vite and served by the app itself: the
// package's default would fetch it from a CDN, which the app never calls
// (see the CSP, which allows 'wasm-unsafe-eval' for it).
import wasmUrl from 'zxing-wasm/reader/zxing_reader.wasm?url'
import type { ReaderOptions } from 'zxing-wasm/reader'

/** Kept by the service worker with the Scanner page, so it reads offline too. */
export const ZXING_WASM_URL = wasmUrl

// The symbologies of useBarcodeScanner's SCAN_FORMATS.
const READER_OPTIONS: ReaderOptions = {
  formats: [ 'QRCode', 'DataMatrix', 'Code128', 'Code39', 'EAN13', 'EAN8', 'UPCA', 'UPCE', 'ITF', 'Codabar' ],
  tryHarder: true,
  tryRotate: true,
  tryInvert: false,
  tryDownscale: true,
  maxNumberOfSymbols: 1,
  // The raw content, GS/RS separators included, as BarcodeDetector gives it:
  // SupplierLabel.parse reads ISO 15434 bag labels from it.
  textMode: 'Plain',
}

/** The text of the first code found in a frame, or null. */
export type FrameDecoder = (image: ImageData) => Promise<string | null>

let loading: Promise<FrameDecoder> | null = null

/** Loads the WebAssembly reader once per page (about 1 MB, then cached). */
export function loadWasmDecoder(): Promise<FrameDecoder> {
  loading ??= (async () => {
    const { prepareZXingModule, readBarcodes } = await import('zxing-wasm/reader')
    await prepareZXingModule({
      overrides: {
        locateFile: (path: string, prefix: string) => (path.endsWith('.wasm') ? wasmUrl : prefix + path),
      },
      fireImmediately: true,
    })
    const decode: FrameDecoder = async (image) => {
      const [result] = await readBarcodes(image, READER_OPTIONS)
      return result?.isValid && result.text ? result.text : null
    }
    return decode
  })().catch((error: unknown) => {
    // Let the next start try again (e.g. the file failed to download).
    loading = null
    throw error
  })
  return loading
}
