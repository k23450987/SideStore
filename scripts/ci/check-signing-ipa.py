"""Check personal-build compatibility without device credentials or a signing identity."""
import io
import plistlib
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as ipa:
    root = 'Payload/SideStore.app/'

    def plist(path):
        return plistlib.loads(ipa.read(root + path))

    info = plist('Info.plist')
    assert info['CFBundleIdentifier'] == 'com.SideStore.SideStore'
    assert info['MinimumOSVersion'] == '15.0'
    assert plist('PlugIns/AltWidgetExtension.appex/Info.plist')['CFBundleIdentifier'] == 'com.SideStore.SideStore.AltWidget'
    with zipfile.ZipFile(io.BytesIO(ipa.read(root + 'SideBackup.ipa'))) as helper:
        assert helper.testzip() is None
        assert 'Payload/SideBackup.app/SideBackup' in helper.namelist()

    # Both personal builds #8 and #9 use this version and compiled model checksum.
    model = plist('AltStore.momd/VersionInfo.plist')
    version = model['NSManagedObjectModel_CurrentVersionName']
    assert version == 'AltStore 17_7'
    assert model['NSManagedObjectModel_VersionChecksums'][version] == 'rv6lYMyqaWxhoR4zN+vGQuMqbP46ZOPPGybJ9zBSncg='
    assert {'Account', 'Team', 'InstalledApp'}.issubset(model['NSManagedObjectModel_VersionHashes'][version])
    executable = ipa.read(root + info['CFBundleExecutable'])
    for name in (b'toggleDisableAppLimit:', b'SigningAccountRow', b'SigningAccountDetailsViewController',
                 b'SideStore.SigningAccounts.v1',
                 b'X-Apple-Client-App-Name', b'X-Apple-I-Client-Bundle-Id'):
        assert name in executable, name
    # Localizations in the main bundle also affect the language iOS selects for system controls.
    assert info['CFBundleDevelopmentRegion'] == 'en'
    assert set(info.get('CFBundleLocalizations', [])) <= {'en'}
    resources = {name[len(root):].split('/', 1)[0] for name in ipa.namelist() if name.startswith(root)}
    languages = {name for name in resources if name.endswith('.lproj')}
    assert languages <= {'Base.lproj', 'en.lproj'}, languages
    strings = plist('en.lproj/SigningAccounts.strings')
    assert b'showSigningAccounts' not in executable
    assert {'Signing Accounts', 'Add Apple Account', 'Choose Signing Account', 'View App IDs',
            'Login Primary', 'Primary Account', 'Additional Accounts', 'Additional Account',
            'Connected', 'Verification Failed', 'Sign In Required', 'Sign Out All Accounts',
            'Sign In Again', '1 App ID', '%d App IDs'} <= strings.keys()
    assert 'Use SideStore Identity' not in strings and b'Use SideStore Identity' not in executable
    assert any('(-20970)' in message and 'Avoid repeated attempts' in message for message in strings.values())
    assert all(key == value for key, value in strings.items())
    print(f'Verified English-only account UI and prompts ({len(strings)} strings).')
    print('Verified SideStore bundle IDs, minimum OS, database compatibility, local limit switch and helper apps.')
