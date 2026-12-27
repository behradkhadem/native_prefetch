# Native Prefetch Flutter plugin podspec (links standalone pure-Swift NativePrefetchCore).
Pod::Spec.new do |s|
  s.name             = 'native_prefetch'
  s.version          = '1.0.1'
  s.summary          = 'Zero-engine native background HTTP prefetching and atomic shared disk caching for Flutter.'
  s.description      = <<-DESC
Zero-engine native background HTTP prefetching and atomic shared disk caching for Flutter.
                       DESC
  s.homepage         = 'https://github.com/behradkhadem/native_prefetch'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Behrad Khadem' => 'behrad.khadem@gmail.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'native_prefetch/Sources/native_prefetch/**/*'
  s.dependency 'Flutter'
  s.dependency 'NativePrefetchCore', '~> 1.0.1'
  s.platform         = :ios, '15.0'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386'
  }
  s.swift_version    = '5.9'
end
