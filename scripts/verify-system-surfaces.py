#!/usr/bin/env python3
"""Validate the built app/extension contract, including simulated signing entitlements."""
import json
import plistlib
import subprocess
import sys
from pathlib import Path

# Arguments: Xcode BUILD_DIR and PROJECT_TEMP_DIR, which honor custom build locations.
products = Path(sys.argv[1])
intermediates = Path(sys.argv[2])
iphone = products / 'Debug-iphonesimulator/whim.app'
watch = iphone / 'Watch/WhimWatch.app'

def plist(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)

for target, platform, bundle, suffix, group in [
    ('whim', 'iphonesimulator', iphone, 'app', 'group.app.whim.shared'),
    ('WhimLiveActivity', 'iphonesimulator', iphone / 'PlugIns/WhimLiveActivity.appex', 'appex', 'group.app.whim.shared'),
    ('WhimWatch', 'watchsimulator', watch, 'app', 'group.app.whim.watch.shared'),
    ('WhimComplication', 'watchsimulator', watch / 'PlugIns/WhimComplication.appex', 'appex', 'group.app.whim.watch.shared'),
]:
    catalog = bundle / 'Assets.car'
    assert catalog.is_file(), f'{target}: missing asset catalog'
    assets = json.loads(subprocess.check_output(['xcrun', '--sdk', platform, 'assetutil', '--info', str(catalog)]))
    assert any(asset.get('Name') == 'whim.small.symbol' and asset.get('AssetType') == 'Vector Glyph'
               for asset in assets), f'{target}: missing compact Whim logo symbol'
    info = plist(bundle / 'Info.plist')
    assert info.get('CFBundleVersion'), f'{target}: missing build version'
    signing = plist(intermediates / f'Debug-{platform}/{target}.build/{target}.{suffix}-Simulated.xcent')
    assert signing.get('com.apple.security.application-groups') == [group], f'{target}: incorrect App Group'
    privacy = plist(bundle / 'PrivacyInfo.xcprivacy')
    reasons = {entry['NSPrivacyAccessedAPIType']: entry['NSPrivacyAccessedAPITypeReasons'] for entry in privacy['NSPrivacyAccessedAPITypes']}
    assert '1C8F.1' in reasons.get('NSPrivacyAccessedAPICategoryUserDefaults', []), f'{target}: missing App Group privacy reason'
    assert privacy['NSPrivacyTracking'] is False, f'{target}: tracking must be disabled'
    if suffix == 'appex':
        assert info['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.widgetkit-extension', target
        assert info['CFBundleVersion'] == plist(bundle.parent.parent / 'Info.plist')['CFBundleVersion'], target

assert plist(iphone / 'Info.plist')['NSSupportsLiveActivities'] is True
assert 'processing' in plist(iphone / 'Info.plist').get('UIBackgroundModes', []), 'iPhone: background maintenance is not enabled'
assert plist(iphone / 'Info.plist').get('BGTaskSchedulerPermittedIdentifiers') == ['app.whim.maintenance'], 'iPhone: maintenance identifier is not permitted'
assert 'self-care' in plist(watch / 'Info.plist').get('WKBackgroundModes', []), 'Watch: extended runtime session mode is not enabled'
watch_extension = watch / 'PlugIns/WhimComplication.appex'
for bundle in [watch, watch_extension]:
    metadata_path = bundle / 'Metadata.appintents/extract.actionsdata'
    assert metadata_path.is_file(), f'{bundle.name}: missing Watch control intent metadata'
    actions = json.loads(metadata_path.read_text())['actions']
    assert 'OpenWatchRecorderIntent' in actions, f'{bundle.name}: missing Watch control intent'
    action = actions['OpenWatchRecorderIntent']
    protocols = action.get('systemProtocols', [])
    assert 'com.apple.link.systemProtocol.OpenEntity' in protocols, 'Watch control must use OpenIntent'
    assert action['supportedModes'] == 2, 'Watch control must open the app before performing'
    assert action['allowedTargets'] == [{'type': 1}], 'Watch control must execute in the main app'
    assert 'com.apple.link.systemProtocol.AudioRecording' not in protocols
for bundle in [iphone, watch]:
    assert 'audio' in plist(bundle / 'Info.plist').get('UIBackgroundModes', []), f'{bundle.name}: background audio recording is not enabled'
    metadata = json.loads((bundle / 'Metadata.appintents/extract.actionsdata').read_text())
    actions = metadata['actions']
    for name, title in [('RecordWhimIntent', 'Record a Whim'), ('StopWhimRecordingIntent', 'Stop Whim Recording')]:
        assert actions[name]['title']['key'] == title
        audio_recording_intent = 'com.apple.link.systemProtocol.AudioRecording' in actions[name].get('systemProtocols', [])
        if bundle == watch and name == 'RecordWhimIntent':
            assert not audio_recording_intent, 'Watch Record must use the foreground recorder without AudioRecordingIntent'
            assert actions[name]['openAppWhenRun'] is True, 'Watch Record must open Whim on watchOS 11'
            # IntentModes.foreground(.immediate) (2): open Whim before performing.
            assert actions[name]['supportedModes'] == 2, 'Watch Record must require immediate foreground execution'
        else:
            assert audio_recording_intent
        shortcuts = [item for item in metadata['autoShortcuts'] if item['actionIdentifier'] == name]
        assert len(shortcuts) == 1, f'{bundle.name}: missing or duplicate {title}'
        assert shortcuts[0]['shortTitle']['key'] == title
        assert shortcuts[0]['phraseTemplates'][0]['key'] == title + ' in ${applicationName}'
    assert actions['StopWhimRecordingIntent']['openAppWhenRun'] is False, 'Stop must not launch recording-first UI'
    if bundle == iphone:
        assert actions['RecordWhimIntent']['authenticationPolicy'] == 0, 'Record must permit locked execution'
        assert actions['RecordWhimIntent']['openAppWhenRun'] is False
        assert actions['StopWhimRecordingIntent']['openAppWhenRun'] is False
        extension = json.loads((iphone / 'PlugIns/WhimLiveActivity.appex/Metadata.appintents/extract.actionsdata').read_text())['actions']
        for metadata_actions in [actions, extension]:
            assert 'OpenIPhoneRecorderIntent' in metadata_actions, 'iPhone control needs an app-opening action to stay off Apple Watch'
            control = metadata_actions['OpenIPhoneRecorderIntent']
            assert 'com.apple.link.systemProtocol.OpenEntity' in control.get('systemProtocols', [])
            assert control['supportedModes'] == 2, 'iPhone control must require foreground execution'
            assert control['openAppWhenRun'] is True, 'iOS 18 must open Whim for the control'
            assert control['allowedTargets'] == [{'type': 1}], 'iPhone control must execute in the main app'
            # LiveActivityIntent routes the recording shortcuts and Live Activity Stop to the app process.
            for intent in ['RecordWhimIntent', 'StopWhimRecordingIntent', 'StopWhimRecordingActivityIntent']:
                assert 'com.apple.link.systemProtocol.SessionStarting' in metadata_actions[intent]['systemProtocols'], f'{intent} must run in the app process'
            activity_stop = metadata_actions['StopWhimRecordingActivityIntent']
            assert activity_stop['openAppWhenRun'] is False
            assert 'com.apple.link.systemProtocol.AudioRecording' in activity_stop['systemProtocols']
            assert activity_stop['isDiscoverable'] is False, 'Keep the session-scoped action out of Shortcuts'
            assert any(parameter['name'] == 'sessionID' and not parameter['isOptional']
                       for parameter in activity_stop['parameters']), 'Live Activity Stop must require its session ID'
            # IntentModes.background (1) + foreground(.dynamic) (8): prefer
            # background capture while retaining permission recovery in Whim.
            assert metadata_actions['RecordWhimIntent']['supportedModes'] == 9, 'Record must prefer background execution in both bundles'

print('Built system surfaces: four App Groups, extension embedding, Live Activity support, recording shortcuts, and control symbols verified.')
