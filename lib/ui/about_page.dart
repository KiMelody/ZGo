import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/page_frame.dart';
import 'widgets/settings_group.dart';

/// Links shown on the about page. Legal pages have zh / en variants picked
/// by the in-app language.
const _kGithubUrl = 'https://github.com/KiMelody/ZGo';
const _kPrivacyUrlZh = 'https://privacy.songsong.org/';
const _kPrivacyUrlEn = 'https://privacy.songsong.org/en.html';
const _kTosUrlZh = 'https://privacy.songsong.org/tos.html';
const _kTosUrlEn = 'https://privacy.songsong.org/tos-en.html';

class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  String _version = '';
  String _build = '';

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _version = info.version;
        _build = info.buildNumber;
      });
    } catch (_) {
      // Version display is best-effort.
    }
  }

  Future<void> _launch(String url) async {
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final en =
        UiSettingsProvider.of(context)?.locale.startsWith('en') ?? false;
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'settings.about'))),
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          // Brand block keeps the page's original top whitespace (24 here
          // plus the frame's 8). Internal gaps stay as before.
          const SizedBox(height: 24),
          Column(
            children: [
              Center(
                child: ClipRRect(
                  // One branded asset in both themes; pill = 999 is a full
                  // circle at 72×72 (no full-radius token exists).
                  borderRadius: BorderRadius.circular(ZRadius.pill),
                  child: Image.asset(
                    'assets/icon/icon.png',
                    width: 72,
                    height: 72,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  'ZGo',
                  style: ZType.display.copyWith(color: ZInk.solid(context)),
                ),
              ),
              const SizedBox(height: 4),
              Center(
                child: Text(
                  _version.isEmpty
                      ? ''
                      : '${tr(context, 'about.version')} $_version ($_build)',
                  style: ZType.sub.copyWith(color: ZInk.muted(context)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          ZSettingsGroup(children: [
            ZSettingsRow(
              icon: ZSymbols.code,
              title: tr(context, 'about.github'),
              trailing: ZSettingsRow.tailIcon(context, ZSymbols.open_in_new),
              onTap: () => _launch(_kGithubUrl),
            ),
            ZSettingsRow(
              icon: ZSymbols.privacy_tip,
              title: tr(context, 'about.privacy'),
              trailing: ZSettingsRow.tailIcon(context, ZSymbols.open_in_new),
              onTap: () => _launch(en ? _kPrivacyUrlEn : _kPrivacyUrlZh),
            ),
            ZSettingsRow(
              icon: ZSymbols.article,
              title: tr(context, 'about.tos'),
              trailing: ZSettingsRow.tailIcon(context, ZSymbols.open_in_new),
              onTap: () => _launch(en ? _kTosUrlEn : _kTosUrlZh),
            ),
            ZSettingsRow(
              icon: ZSymbols.description,
              title: tr(context, 'about.licenses'),
              trailing: ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
              onTap: () => showLicensePage(
                context: context,
                applicationName: 'ZGo',
                applicationVersion:
                    _version.isEmpty ? null : '$_version+$_build',
              ),
            ),
          ]),
          // Disclaimer is outside the group; the page frame owns the outer
          // edges, so 16 horizontal / 16 vertical here matches the card
          // content inset.
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ZSpacing.card,
              vertical: ZSpacing.card,
            ),
            child: Text(
              tr(context, 'about.disclaimer'),
              textAlign: TextAlign.center,
              style: ZType.sub.copyWith(color: ZInk.ghost(context)),
            ),
          ),
        ],
      ),
    );
  }
}
