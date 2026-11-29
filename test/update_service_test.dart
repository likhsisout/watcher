import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:watcher/services/app_update_service.dart';

/// Fake GitHub: `/releases/latest` returns v4.3.2+26 with one APK asset.
/// Set [githubDown] to simulate rate-limit/outage and exercise the
/// raw-content fallback (.watcher_version + CHANGELOG.md).
MockClient _fakeGithub({bool githubDown = false}) {
  return MockClient((request) async {
    final url = request.url.toString();

    if (url.contains('api.github.com') && url.contains('/releases')) {
      if (githubDown) {
        return http.Response('rate limited', 403);
      }

      return http.Response(
        jsonEncode(<String, dynamic>{
          'tag_name': 'v4.3.2+26',
          'name': 'Watcher v4.3.2',
          'body': 'Fixes',
          'html_url':
              'https://github.com/Likhon545466/watcher/releases/tag/v4.3.2+26',
          'published_at': '2026-11-01T00:00:00Z',
          'prerelease': false,
          'assets': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'Watcher-v4.3.2-build26.apk',
              'browser_download_url': 'https://example.invalid/w.apk',
              'size': 1024,
              'download_count': 3,
            },
          ],
        }),
        200,
      );
    }

    if (url.endsWith('/.watcher_version')) {
      return http.Response('4.3.2+26\n', 200);
    }

    if (url.endsWith('/CHANGELOG.md')) {
      return http.Response('## [4.3.2]\n- Fixes\n\n## [4.3.1]\n- Old\n', 200);
    }

    return http.Response('not found', 404);
  });
}

void main() {
  group('AppReleaseInfo Version Comparison Tests', () {
    test('Detects newer semantic patch version', () {
      const release = AppReleaseInfo(
        tagName: 'v4.2.8',
        version: '4.2.8',
        title: 'Watcher v4.2.8',
        releaseNotes: 'Bug fixes',
        htmlUrl: 'https://github.com/Likhon545466/watcher/releases/tag/v4.2.8',
      );

      expect(release.isNewerThan('v4.2.7'), isTrue);
      expect(release.isNewerThan('4.2.7'), isTrue);
      expect(release.isNewerThan('4.2.8'), isFalse);
      expect(release.isNewerThan('4.2.9'), isFalse);
    });

    test('Detects newer semantic minor and major versions', () {
      const releaseMinor = AppReleaseInfo(
        tagName: 'v4.3.0',
        version: '4.3.0',
        title: 'Watcher v4.3.0',
        releaseNotes: 'New features',
        htmlUrl: 'https://github.com/Likhon545466/watcher/releases/tag/v4.3.0',
      );
      expect(releaseMinor.isNewerThan('4.2.9'), isTrue);

      const releaseMajor = AppReleaseInfo(
        tagName: 'v5.0.0',
        version: '5.0.0',
        title: 'Watcher v5.0.0',
        releaseNotes: 'Major redesign',
        htmlUrl: 'https://github.com/Likhon545466/watcher/releases/tag/v5.0.0',
      );
      expect(releaseMajor.isNewerThan('4.9.9'), isTrue);
    });

    test('Handles build numbers comparison when versions match', () {
      const release = AppReleaseInfo(
        tagName: 'v4.2.7+22',
        version: '4.2.7+22',
        title: 'Watcher v4.2.7 (Build 22)',
        releaseNotes: 'Maintenance update',
        htmlUrl: 'https://github.com/Likhon545466/watcher/releases/tag/v4.2.7',
      );

      expect(release.isNewerThan('4.2.7', '21'), isTrue);
      expect(release.isNewerThan('4.2.7', '22'), isFalse);
      expect(release.isNewerThan('4.2.7', '23'), isFalse);
    });

    test('Formats APK file size correctly', () {
      const release = AppReleaseInfo(
        tagName: 'v4.2.7',
        version: '4.2.7',
        title: 'Watcher v4.2.7',
        releaseNotes: 'Release',
        htmlUrl: 'https://github.com/Likhon545466/watcher/releases/tag/v4.2.7',
        apkSize: 36700160, // ~35.0 MB
      );

      expect(release.formattedApkSize, '35.0 MB');
    });

    group('network (mocked)', () {
      late http.Client originalClient;

      setUp(() => originalClient = AppUpdateService.client);
      tearDown(() => AppUpdateService.client = originalClient);

      test('getLatestRelease parses the GitHub API release', () async {
        AppUpdateService.client = _fakeGithub();

        final release = await AppUpdateService.getLatestRelease();

        expect(release, isNotNull);
        expect(release!.tagName, 'v4.3.2+26');
        expect(release.apkName, 'Watcher-v4.3.2-build26.apk');
        expect(release.downloadCount, 3);
      });

      test('getLatestRelease falls back to raw files when API fails', () async {
        AppUpdateService.client = _fakeGithub(githubDown: true);

        final release = await AppUpdateService.getLatestRelease();

        expect(release, isNotNull);
        expect(release!.tagName, 'v4.3.2+26');
        expect(release.releaseNotes, contains('Fixes'));
      });

      test('checkForNewVersion returns null when on latest version', () async {
        AppUpdateService.client = _fakeGithub();

        final release = await AppUpdateService.checkForNewVersion(
          currentVersion: '99.0.0',
          buildNumber: '999',
        );

        expect(release, isNull);
      });

      test('checkForNewVersion returns release when older version provided',
          () async {
        AppUpdateService.client = _fakeGithub();

        final release = await AppUpdateService.checkForNewVersion(
          currentVersion: '1.0.0',
          buildNumber: '1',
        );

        expect(release, isNotNull);
        expect(release!.tagName.isNotEmpty, isTrue);
      });
    });
  });
}
