# Quick Look and Spotlight for MAD files

[The bundle script](../bundle.sh) registers `com.tooot.ToooT.mad` so Finder can associate projects with ToooT. It creates no preview extension or metadata importer. [Package.swift](../Package.swift) builds the helpers in `ToooT_IO`. This guide describes integration work for a future packaged build.

## Existing helpers

| Source | Call | Result |
|---|---|---|
| [MADMetadata.swift](../Sources/ToooT_IO/MADMetadata.swift) | `MADMetadataReader.read(url:)` | Optional title, format, counts, instrument names and file size for MAD or recognized MOD input |
| [MADThumbnail.swift](../Sources/ToooT_IO/MADThumbnail.swift) | `MADThumbnail.renderCGImage(url:size:)` | Optional density image for a preview |
| [MADThumbnail.swift](../Sources/ToooT_IO/MADThumbnail.swift) | `MADThumbnail.renderPNG(url:size:)` | Optional PNG data, default size 256 |

A host that already links `ToooT_IO` can request both outputs without starting the audio engine.

```swift
import Foundation
import ToooT_IO

func previewData(for url: URL) -> (MADMetadata, Data)? {
    guard let metadata = MADMetadataReader.read(url: url),
          let image = MADThumbnail.renderPNG(url: url, size: 512)
    else { return nil }
    return (metadata, image)
}
```

## Packaging plan

1. Add a macOS Quick Look preview extension to the packaging project. Register the same MAD content type as the app. Pass the selected file URL to the thumbnail helper and handle a missing image.
2. Add a Spotlight metadata importer that calls the reader. Map the title and instrument names to searchable attributes and build a description from format and counts.
3. Embed and sign the extension bundles with the app. Test Finder preview and Spotlight indexing on a clean installation. App Intents metadata extraction for Shortcuts is a separate build step.

## Compatibility checks

Compare metadata against [the binary layout](MAD_FORMAT.md) for a legacy project, a UTF-8 title, an empty song and a version 4 file with 256 channels. The thumbnail reader combines the channel bytes at 293 and 291 for version 3 onward. The metadata reader currently reads only byte 293. At 256 channels it can report zero and calculate the wrong instrument-header offset. The metadata reader also decodes the title as ASCII, so UTF-8 names can be missing. Resolve both discrepancies before relying on indexed counts or names.

Use truncated files to exercise missing results. A readable preview cannot establish that the entire project will load.
