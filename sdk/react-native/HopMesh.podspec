require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name         = "HopMesh"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = package["homepage"]
  s.license      = { :type => "Apache-2.0", :file => "LICENSE.md" }
  s.authors      = { "Hop Mesh, LLC" => "jason@waldrip.net" }
  s.platforms    = { :ios => "16.0" }
  s.source       = { :git => "https://github.com/hopmesh/hop.git", :tag => "v#{s.version}" }

  vendor = File.join(__dir__, "ios", "vendor")
  raise "HopMesh native sources and framework are not staged" unless File.directory?(vendor)
  s.source_files = "ios/*.{h,m,mm,swift}", "ios/vendor/Sources/**/*.swift"
  s.vendored_frameworks = "ios/vendor/libhop.xcframework"
  s.static_framework = true
  s.swift_version = "5.9"

  # The React Native runtime this module bridges to.
  s.dependency "React-Core"


  # New Architecture (Fabric/TurboModules) interop: the classic bridge module here runs under the
  # interop layer when the New Architecture is enabled, so no extra codegen is required.
  if respond_to?(:install_modules_dependencies, true)
    install_modules_dependencies(s)
  end
end
