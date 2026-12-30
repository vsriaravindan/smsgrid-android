/// About, privacy promise and open-source licences.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'design.dart';
import 'shell.dart';

class AboutScreen extends StatefulWidget {
  const AboutScreen({super.key});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  String? _version;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _version = info.version);
    } catch (_) {}
  }

  Future<void> _open(String url) async {
    try {
      final Uri uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 16, 6),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 6),
                    Text('About SMSGrid', style: Typo.title(skin.text, size: 18)),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                  children: <Widget>[
                    Center(
                      child: Column(
                        children: <Widget>[
                          Image.asset('assets/logo_mark.png', width: 72, height: 72),
                          const SizedBox(height: 12),
                          Text('SMSGrid', style: Typo.hero(skin.text, size: 22)),
                          const SizedBox(height: 4),
                          Text(
                            _version == null ? 'Offline SMS organizer' : 'Version $_version · MIT licensed',
                            style: Typo.body(skin.textFaint, size: 12),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),
                    const SectionHeader(title: 'Privacy promise'),
                    Glass(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          for (final (IconData, String, String) row in <(IconData, String, String)>[
                            (Icons.wifi_off_rounded, 'No internet permission',
                                'The release APK has no INTERNET permission. Messages, balances and reminders never leave this phone.'),
                            (Icons.person_off_outlined, 'No account',
                                'No sign-in, no phone number, no profile, no cloud sync.'),
                            (Icons.analytics_outlined, 'No telemetry',
                                'No analytics SDK, no crash upload, no advertising ID.'),
                            (Icons.lock_outline_rounded, 'Your backup, your file',
                                'Backups are encrypted with AES-256-GCM using a passphrase only you know. The passphrase is never stored.'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Icon(row.$1, size: 17, color: skin.accent),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Text(row.$2,
                                            style: Typo.body(skin.text, size: 12.5,
                                                weight: FontWeight.w600)),
                                        const SizedBox(height: 2),
                                        Text(row.$3,
                                            style: Typo.body(skin.textFaint,
                                                size: 11.5, height: 1.4)),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    const SectionHeader(title: 'App'),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: Column(
                        children: <Widget>[
                          ListTile(
                            leading: Icon(Icons.description_outlined,
                                size: 18, color: skin.textDim),
                            title: const Text('Open-source licences'),
                            trailing: Icon(Icons.chevron_right_rounded,
                                size: 18, color: skin.textFaint),
                            onTap: () => showLicensePage(
                              context: context,
                              applicationName: 'SMSGrid',
                              applicationVersion: _version ?? '',
                            ),
                          ),
                          ListTile(
                            leading: Icon(Icons.code_rounded,
                                size: 18, color: skin.textDim),
                            title: const Text('Source code on GitHub'),
                            subtitle: const Text('github.com/vsriaravindan/smsgrid-android'),
                            trailing: Icon(Icons.open_in_new_rounded,
                                size: 16, color: skin.textFaint),
                            onTap: () => _open(
                                'https://github.com/vsriaravindan/smsgrid-android'),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),
                    Center(
                      child: Text(
                        'Made by Sri Aravindan.',
                        style: Typo.body(skin.textFaint, size: 11.5),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
