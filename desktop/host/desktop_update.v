module host

import crypto.sha256
import io
import json2 as json
import net.urllib
import os
import semver

const desktop_releases_api = 'https://api.github.com/repos/guweigang/vhttpd/releases'
const desktop_release_page = 'https://github.com/guweigang/vhttpd/releases/tag/'

pub struct DesktopUpdate {
pub:
	version   string
	url       string
	archive   RuntimeReleaseAsset
	checksums RuntimeReleaseAsset
}

pub struct SoftwareUpdates {
pub:
	desktop DesktopUpdate
	runtime RuntimeDownload
}

pub fn check_desktop_update(current string, job RuntimeJob) !DesktopUpdate {
	return check_software_updates(current, '', job)!.desktop
}

pub fn check_software_updates(current_desktop string, current_runtime string, job RuntimeJob) !SoftwareUpdates {
	platform := local_runtime_platform()
	if platform == '' { return error('当前平台没有可检查的官方安装包。') }
	if !os.is_file(runtime_curl()) { return error('系统缺少 curl，无法检查更新。') }

	mut desktop := DesktopUpdate{}
	mut runtime := RuntimeDownload{}
	mut desktop_floor := current_desktop
	mut runtime_floor := current_runtime
	for page := 1; ; page++ {
		url := '${desktop_releases_api}?per_page=50&page=${page}'
		raw := job.curl(url, ['--fail', '--silent', '--show-error', '--proto', '=https',
			'--connect-timeout', '5', '--max-time', '10', '--max-filesize', '4194304', '--header',
			'Accept: application/vnd.github+json'], 11000) or {
			if err.msg() == '操作已取消。' { return err }
			return error('无法检查更新。请检查网络后重试。')
		}
		releases := json.decode[[]RuntimeRelease](raw) or {
			return error('无法读取 GitHub 发布信息，请稍后重试。')
		}
		candidate := newest_desktop_update(releases, desktop_floor, platform)!
		if candidate.version != '' {
			desktop = candidate
			desktop_floor = candidate.version
		}
		runtime_candidate := newest_runtime_update(releases, runtime_floor, platform)
		if runtime_candidate.tag != '' {
			runtime = runtime_candidate
			runtime_floor = runtime.tag[1..]
		}
		if releases.len < 50 { break }
	}
	return SoftwareUpdates{ desktop: desktop, runtime: runtime }
}

fn newest_runtime_update(releases []RuntimeRelease, current string, platform string) RuntimeDownload {
	mut best := semver.from(current) or { return RuntimeDownload{} }
	mut update := RuntimeDownload{}
	for release in releases {
		if release.draft || release.prerelease || !release.tag_name.starts_with('v') { continue }
		version := release.tag_name[1..]
		candidate := semver.from(version) or { continue }
		if candidate.prerelease != '' || candidate.str() != version || candidate <= best {
			continue
		}
		choice := runtime_download_for(release, platform) or { continue }
		best = candidate
		update = choice
	}
	return update
}

pub fn (update DesktopUpdate) can_download() bool {
	return update.archive.name != '' && update.checksums.name != ''
}

pub fn download_workbench_update(update DesktopUpdate, directory string, job RuntimeJob) !string {
	if !update.can_download() || !os.is_dir(directory) {
		return error('请先选择下载目录并检查此版本的 SHA256 校验文件。')
	}
	final := os.join_path(directory, update.archive.name)
	if os.exists(final) || os.is_link(final) {
		return error('下载目录中已有同名文件，请选择另一个目录。')
	}
	temp := os.join_path(directory, '.workbench-download-' + new_remote_id()!)
	os.mkdir(temp, mode: 0o700)!
	defer { os.rmdir_all(temp) or {} }
	archive := job.download_release_archive(update.archive, update.checksums, temp)!
	job.stage('正在校验 SHA256…')
	expected := checksum_for(os.read_file(archive + '.sha256')!, update.archive.name)!
	mut file := os.open(archive)!
	mut hash := sha256.new()
	io.cp(mut file, mut hash) or {
		file.close()
		return err
	}
	file.close()
	if hash.sum([]u8{}).hex() != expected {
		return error('SHA256 不一致，下载的工作台包未保存。')
	}
	move_runtime_directory(archive, final)!
	return final
}

fn newest_desktop_update(releases []RuntimeRelease, current string, platform string) !DesktopUpdate {
	mut best := semver.from(current)!
	mut update := DesktopUpdate{}
	prefix := 'vhttpd-workbench-${platform}-'
	suffix := if platform.starts_with('linux-') { '.tar.gz' } else { '.zip' }
	for release in releases {
		if release.draft || release.prerelease { continue }
		tag := release.tag_name
		desktop_tag := tag.starts_with('desktop-v')
		if !desktop_tag && !tag.starts_with('v') { continue }
		tag_version := if desktop_tag { tag['desktop-v'.len..] } else { tag[1..] }
		parsed_tag := semver.from(tag_version) or { continue }
		if parsed_tag.prerelease != '' || parsed_tag.str() != tag_version { continue }
		for asset in release.assets {
			if asset.size <= 0 || !asset.name.starts_with(prefix) || !asset.name.ends_with(suffix)
				|| !official_asset_url(asset.browser_download_url) {
				continue
			}
			version := asset.name[prefix.len..asset.name.len - suffix.len]
			if desktop_tag && version != tag_version { continue }
			candidate := semver.from(version) or { continue }
			if candidate.prerelease != '' || candidate.str() != version || candidate <= best {
				continue
			}
			best = candidate
			sums := desktop_update_checksums(release, asset)
			update = DesktopUpdate{ version: version, url: desktop_release_page + urllib.path_escape(tag), archive: asset, checksums: sums }
		}
	}
	return update
}

fn desktop_update_checksums(release RuntimeRelease, archive RuntimeReleaseAsset) RuntimeReleaseAsset {
	if archive.size > 268435456 { return RuntimeReleaseAsset{} }
	// Standalone release workflow publishes SHA256SUMS. Older Mac releases
	// used a per-package -SHA256SUMS.txt.
	for name in [archive.name + '.sha256', archive.name.trim_string_right('.zip') + '-SHA256SUMS.txt',
		'SHA256SUMS'] {
		matches := release.assets.filter(it.name == name && it.size > 0 && it.size <= 1048576
			&& official_asset_url(it.browser_download_url))
		if matches.len == 1 { return matches[0] }
	}
	return RuntimeReleaseAsset{}
}
