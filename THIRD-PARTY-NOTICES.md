# Third-party notices

Album's own code is under the license in [LICENSE.md](LICENSE.md). It uses the work of other people, under their own licenses.
The Swift packages are not in this repository: Xcode downloads them for a build, and each one brings its license text.

## Swift packages

| Package | License |
|---|---|
| [async-http-client](https://github.com/swift-server/async-http-client) | Apache-2.0 |
| [BigInt](https://github.com/attaswift/BigInt) | MIT |
| [Citadel](https://github.com/orlandos-nl/Citadel) | MIT |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | MIT |
| [jmespath.swift](https://github.com/jmespath/jmespath.swift) | Apache-2.0 |
| [soto](https://github.com/soto-project/soto) | Apache-2.0 |
| [soto-core](https://github.com/soto-project/soto-core) | Apache-2.0 |
| [swift-algorithms](https://github.com/apple/swift-algorithms) | Apache-2.0 |
| [swift-asn1](https://github.com/apple/swift-asn1) | Apache-2.0 |
| [swift-async-algorithms](https://github.com/apple/swift-async-algorithms) | Apache-2.0 |
| [swift-atomics](https://github.com/apple/swift-atomics) | Apache-2.0 |
| [swift-certificates](https://github.com/apple/swift-certificates) | Apache-2.0 |
| [swift-collections](https://github.com/apple/swift-collections) | Apache-2.0 |
| [swift-configuration](https://github.com/apple/swift-configuration) | Apache-2.0 |
| [swift-crypto](https://github.com/apple/swift-crypto) | Apache-2.0 |
| [swift-distributed-tracing](https://github.com/apple/swift-distributed-tracing) | Apache-2.0 |
| [swift-http-structured-headers](https://github.com/apple/swift-http-structured-headers) | Apache-2.0 |
| [swift-http-types](https://github.com/apple/swift-http-types) | Apache-2.0 |
| [swift-log](https://github.com/apple/swift-log) | Apache-2.0 |
| [swift-metrics](https://github.com/apple/swift-metrics) | Apache-2.0 |
| [swift-nio](https://github.com/apple/swift-nio) | Apache-2.0 |
| [swift-nio-extras](https://github.com/apple/swift-nio-extras) | Apache-2.0 |
| [swift-nio-http2](https://github.com/apple/swift-nio-http2) | Apache-2.0 |
| [swift-nio-ssh](https://github.com/Wellz26/swift-nio-ssh) | Apache-2.0 |
| [swift-nio-ssl](https://github.com/apple/swift-nio-ssl) | Apache-2.0 |
| [swift-nio-transport-services](https://github.com/apple/swift-nio-transport-services) | Apache-2.0 |
| [swift-numerics](https://github.com/apple/swift-numerics) | Apache-2.0 |
| [swift-service-context](https://github.com/apple/swift-service-context) | Apache-2.0 |
| [swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle) | Apache-2.0 |
| [swift-system](https://github.com/apple/swift-system) | Apache-2.0 |

Whoever passes on a built Album.app has to pass on these license and notice texts with it.

## Face recognition

The model [AuraFace-v1](https://huggingface.co/fal/AuraFace-v1) by fal, Apache-2.0. It is not in this repository. Album
downloads one fixed version of it and checks its SHA-256.

## In this repository

- **The word list for passphrases** comes from the
  [EFF's long word list](https://www.eff.org/deeplinks/2016/07/new-wordlists-random-passphrases) by the Electronic Frontier
  Foundation, [CC BY 3.0 US](https://creativecommons.org/licenses/by/3.0/us/). The dice numbers and the words with a hyphen are
  left out.
- **The sample photos** of the first run, and those in the screenshots, are free pictures from [Unsplash](https://unsplash.com)
  under the [Unsplash License](https://unsplash.com/license), through [Lorem Picsum](https://picsum.photos). The first run's
  photos are listed in [App/Start/Photos.md](App/Start/Photos.md).

## For the tests

`scripts/fetch-fixtures.sh` downloads a RAW photo from [raw.pixls.us](https://raw.pixls.us) (CC0) and two NASA portraits (public
domain). They are not in this repository.
