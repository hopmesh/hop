// React Native autolinking config for @hop-mesh/react-native. It tells the RN CLI where the native
// module lives on each platform so a consuming app links it without manual steps (pod install on iOS,
// a Gradle sync on Android).
module.exports = {
  dependency: {
    platforms: {
      // Nothing to declare for iOS. The CLI finds HopMesh.podspec at the package root by itself, and
      // its schema allows only `scriptPhases` and `configurations` here. A `podspecPath` key made
      // every CLI command in a consuming app print "contains invalid configuration".
      ios: {},
      android: {
        sourceDir: "./android",
        packageImportPath: "import sh.hopme.reactnative.HopMeshPackage;",
        packageInstance: "new HopMeshPackage()",
      },
    },
  },
};
