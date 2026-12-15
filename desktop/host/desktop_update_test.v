module host

import os

fn update_fixture_release(tag string, version string, platform string) RuntimeRelease {
	extension := if platform.starts_with('linux-') { 'tar.gz' } else { 'zip' }
	name := 'vhttpd-workbench-${platform}-${version}.${extension}'
	return RuntimeRelease{
		tag_name: tag
		assets:   [RuntimeReleaseAsset{
			name:                 name
			size:                 100
			browser_download_url: 'https://github.com/guweigang/vhttpd/releases/download/${tag}/${name}'
		}]
	}
}

fn test_desktop_update_compares_asset_version_and_filters_platform() ! {
	draft := update_fixture_release('desktop-v4.0.0', '4.0.0', 'macos-arm64')
	preview := update_fixture_release('desktop-v3.0.0-rc.1', '3.0.0-rc.1', 'macos-arm64')
	releases := [
		RuntimeRelease{ ...draft, draft: true },
		RuntimeRelease{ ...preview, prerelease: true },
		update_fixture_release('desktop-v2.0.0', '2.0.0', 'windows-amd64'),
		update_fixture_release('v8.0.0', '0.1.9', 'macos-arm64'),
		update_fixture_release('desktop-v0.1.10', '0.1.10', 'macos-arm64'),
	]
	update := newest_desktop_update(releases, '0.1.9-dev.g123', 'macos-arm64')!
	assert update.version == '0.1.10'
	assert update.url == desktop_release_page + 'desktop-v0.1.10'
	assert newest_desktop_update(releases, '0.1.10', 'macos-arm64')!.url == ''
	assert newest_desktop_update(releases, '1.0.0', 'windows-amd64')!.version == '2.0.0'
	assert newest_desktop_update(releases, '0.1.0', 'linux-amd64')!.url == ''
}

fn test_desktop_update_accepts_stable_over_same_base_preview() ! {
	releases := [update_fixture_release('v0.9.0', '0.1.0', 'linux-arm64')]
	update := newest_desktop_update(releases, '0.1.0-dev.g123', 'linux-arm64')!
	assert update.version == '0.1.0'
	assert update.url == desktop_release_page + 'v0.9.0'
}

fn test_update_uses_platform_archive_and_publish_checksum() ! {
	base := update_fixture_release('desktop-v0.3.0', '0.3.0', 'windows-amd64')
	sum := RuntimeReleaseAsset{ name: 'SHA256SUMS', size: 100, browser_download_url: 'https://github.com/guweigang/vhttpd/releases/download/desktop-v0.3.0/SHA256SUMS' }
	assert !newest_desktop_update([base], '0.2.2', 'windows-amd64')!.can_download()
	with_checksum := RuntimeRelease{ ...base, assets: [base.assets[0], sum] }
	update := newest_desktop_update([with_checksum], '0.2.2', 'windows-amd64')!
	assert update.can_download() && update.checksums == sum
	assert update.archive == base.assets[0]
}

fn test_runtime_update_filters_unsupported_and_development_packages() {
	name := 'vhttpd-windows-amd64.zip'
	good := RuntimeRelease{
		tag_name: 'v0.10.0'
		assets:   [
			RuntimeReleaseAsset{ name: name, size: 200, browser_download_url: 'https://github.com/guweigang/vhttpd/releases/download/v0.10.0/' + name },
			RuntimeReleaseAsset{ name: name + '.sha256', size: 100, browser_download_url: 'https://github.com/guweigang/vhttpd/releases/download/v0.10.0/' + name + '.sha256' },
		]
	}
	preview := RuntimeRelease{ ...good, tag_name: 'v0.12.0', prerelease: true }
	incomplete := RuntimeRelease{ ...good, tag_name: 'v0.11.0', assets: [good.assets[0]] }
	desktop := update_fixture_release('desktop-v9.0.0', '9.0.0', 'windows-amd64')
	assert newest_runtime_update([desktop, preview, incomplete, good], '0.9.2', 'windows-amd64').tag == 'v0.10.0'
	assert newest_runtime_update([good], '0.10.0', 'windows-amd64').tag == ''
	assert newest_runtime_update([good], '0.9.2', 'linux-amd64').tag == ''
}

fn test_macos_workbench_update_validates_bundle_before_atomic_replacement() ! {
	$if macos {
		root := os.join_path(os.temp_dir(), 'workbench-update-test-' + new_remote_id()!)
		defer { os.rmdir_all(root) or {} }
		source := os.join_path(root, 'source', workbench_app_name)
		contents := os.join_path(source, 'Contents')
		binary := os.join_path(contents, 'MacOS', 'vhttpd-workbench')
		os.mkdir_all(os.dir(binary))!
		os.write_file(binary, "#!/bin/sh\nprintf 'vhttpd workbench 9.0.0\\n'\n")!
		os.chmod(binary, 0o755)!
		os.write_file(os.join_path(contents, 'Info.plist'), '<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.vhttpd.workbench.prototype</string>
<key>CFBundleExecutable</key><string>vhttpd-workbench</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>VHTTPDReleaseVersion</key><string>9.0.0</string>
</dict></plist>')!
		job := RuntimeJob{}
		job.command('/usr/bin/codesign', ['--sign', '-', source], 10000)!
		archive := os.join_path(root, 'update.zip')
		job.command('/usr/bin/ditto', ['-c', '-k', '--keepParent', source, archive], 10000)!
		stage := os.join_path(root, 'stage')
		os.mkdir(stage)!
		unpack_workbench_update(archive, stage, '9.0.1', job) or {
			assert err.msg() == 'Workbench 安装包的应用标识或版本不匹配。'
			os.rmdir_all(stage)!
		}
		os.mkdir(stage)!
		unpack_workbench_update(archive, stage, '9.0.0', job)!
		candidate := os.join_path(stage, workbench_app_name)
		target := os.join_path(root, workbench_app_name)
		os.mkdir(target)!
		os.write_file(os.join_path(target, 'previous'), '')!
		exchange_workbench_bundles(target, candidate)!
		assert os.is_file(os.join_path(candidate, 'previous'))
		assert workbench_update_target(os.join_path(target, 'Contents', 'MacOS', 'vhttpd-workbench')) == os.real_path(target)
		exchange_workbench_bundles(target, candidate)!
		assert os.is_file(os.join_path(target, 'previous'))
	}
}
