Pod::Spec.new do |s|
  s.name             = 'NativePrefetchCore'
  s.version          = '1.0.1'
  s.summary          = 'Standalone pure-Swift core for native_prefetch (zero Flutter.framework dependency).'
  s.description      = <<-DESC
Pure-Swift background HTTP prefetching engine, RFC 8785 JCS canonicalizer,
NPF1 atomic disk dropbox, and CryptoKit AES-256-GCM envelope encryption designed
to run inside iOS UNNotificationServiceExtension targets under the 24 MB memory limit.
                       DESC
  s.homepage         = 'https://github.com/behradkhadem/native_prefetch'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'Behrad Khadem' => 'behrad.khadem@gmail.com' }
  s.source           = { :git => 'https://github.com/behradkhadem/native_prefetch.git', :tag => s.version.to_s }
  s.source_files     = 'native/NativePrefetchCore/Sources/NativePrefetchCore/**/*.swift'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.9'
  s.frameworks       = 'Foundation', 'Security', 'CryptoKit', 'UserNotifications', 'BackgroundTasks'
end
