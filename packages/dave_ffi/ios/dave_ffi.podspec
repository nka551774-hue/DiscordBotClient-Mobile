Pod::Spec.new do |s|
  s.name             = 'dave_ffi'
  s.version          = '0.1.0'
  s.summary          = 'Discord DAVE end-to-end encryption (davey) for Dart FFI.'
  s.homepage         = 'https://github.com/Snazzah/davey'
  s.license          = { :type => 'MIT' }
  s.author           = { 'DiscordBotClient' => 'noreply@users.noreply.github.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.platform         = :ios, '13.0'
  # Built in CI from native/dave_ffi (Rust cdylib wrapped as a framework).
  # Dart opens it with DynamicLibrary.open('DaveNative.framework/DaveNative').
  s.vendored_frameworks = 'DaveNative.xcframework'
end
