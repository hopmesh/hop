# React Native Quickstart

`@hop-mesh/react-native` packages the Hop native sources and libraries with its JavaScript API. A native build is required; Expo Go cannot load the module. The package requires React Native 0.77.3 or newer, iOS 16 or newer, and Android API 29 or newer with Kotlin 2.2.10 or newer.

## Install from a release

Install the package from the GitHub release by its address. Replace `X.Y.Z` with the release version:

```sh
VERSION=X.Y.Z
npm install "https://github.com/hopmesh/hop/releases/download/v$VERSION/hop-mesh-react-native-$VERSION.tgz"
```

Run `pod install` in the app's iOS directory. Autolinking adds the `HopMesh` pod; no separate Hop pods or local Hop Maven repository are needed. The [package README](../sdk/react-native/README.md) covers upgrades and how to check where the file came from.

## Stage from this repository

Build the native artifacts with the repository's builders, or obtain a signed native artifact bundle from the release pipeline. For an AGP 9 host, set `android.builtInKotlin=false` and `android.newDsl=false` in `android/gradle.properties`. Before building Android libraries, install the NDK version declared in HopDemo's `android/build.gradle` and set `ANDROID_NDK_HOME` to that NDK directory. From the repository root:

```sh
# Use a signed native artifact bundle:
node sdk/react-native/scripts/stage-native.mjs --bundle /path/to/native-bundle

# Or stage artifacts built in this checkout:
sdk/apple/build-xcframework.sh
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$(sed -n 's/^[[:space:]]*ndkVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' apps/react-native/HopDemo/android/build.gradle)"
bash tools/build-aar.sh
node sdk/react-native/scripts/stage-native.mjs
```

The tree mode expects the XCFramework at `sdk/apple/Frameworks/libhop.xcframework` and Android libraries at `apps/android/HopDemo/generated/jniLibs`. Pass `--xcframework` or `--jni-libs` to override those locations. Tree mode supports local packing but is refused when publishing. `--platform ios` or `--platform android` stages one platform; `--sources-only` is for compilation checks and cannot be packed.

Install dependencies and create a tarball:

```sh
cd sdk/react-native
npm ci
npm pack
```

Install that tarball into the application, then run `pod install` from its `ios` directory or build the Android app with Gradle.

## Host permissions

For BLE on iOS, add a nonempty `NSBluetoothAlwaysUsageDescription` to the app's Info.plist. LAN registration requires `_hoplan._tcp` in `NSBonjourServices`. Set `NSLocalNetworkUsageDescription` to explain the local-network permission prompt. A missing registration key leaves that bearer disabled, and enabling it returns `hop_bearer_unavailable` with the missing key.

On Android, request `BLUETOOTH_SCAN`, `BLUETOOTH_CONNECT`, and `BLUETOOTH_ADVERTISE` at runtime on API 31 and newer. On API 29 and 30, declare and request `ACCESS_FINE_LOCATION` in the host app. When both device and target are API 37 or newer, request `ACCESS_LOCAL_NETWORK` for LAN. A bearer with a missing permission starts disabled; request the permission and call `setBearerEnabled` to start it.

The bridge registers BLE and LAN. Meshtastic sources are included in the package but are not registered by this bridge. Relay transport remains the app's responsibility.
