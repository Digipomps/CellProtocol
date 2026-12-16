"""Check the 15.12 step: the 11.12 mention additions and agenda.choices; rerun old suites."""
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import apply_decisions_2026_12_15_mentions_agenda as current
from target_validation import check_schema, engine, validation_errors

HERE = current.HERE
RESULT = HERE / 'TARGET-VALIDATION-2026-12-15-MENTIONS-AGENDA.json'
SWIFT = HERE.parent.parent / 'Sources/CellBase/PersistingCells/EntityRelationRecordV1.swift'
SESSION = current.previous.SESSION_UUID


def historical_regressions():
    """The 21.11 suite asserts byte identity with its own target; run it on that target."""
    with tempfile.TemporaryDirectory(prefix='entitydata-agenda-regression-') as temporary:
        directory = Path(temporary) / 'review'
        shutil.copytree(HERE, directory, ignore=shutil.ignore_patterns('__pycache__'))
        for script in ('apply_decisions_2026_11_21_conference.py',
                       'validate_decisions_2026_11_21_conference.py'):
            result = subprocess.run([sys.executable, '-B', script], cwd=directory,
                                    capture_output=True, text=True, env=os.environ.copy())
            if result.returncode:
                raise RuntimeError(script + '\n' + result.stdout + result.stderr)
        result = json.loads((directory / 'TARGET-VALIDATION-2026-11-21-CONFERENCE.json').read_text())
        return {**result['historicalRegressionChecks'], '2026-11-21-CONFERENCE': result['checks']}


def main():
    checks = []

    def check(label, condition):
        if not condition:
            raise AssertionError(label)
        checks.append(label)

    before = current.previous.build_artifacts()
    actual = {name: json.loads((HERE / name).read_text()) for name in before}
    schema = actual['EntityData.v2.schema.json']
    graph = actual['EntityRepresentation.v2.schema.json']
    example = actual['EntityData.v2.example.json']
    old_schema = before['EntityData.v2.schema.json']
    old_example = before['EntityData.v2.example.json']
    defs, old_defs = schema['$defs'], old_schema['$defs']

    for name, value in current.build_artifacts().items():
        check('Reproducible bytes: ' + name, (HERE / name).read_bytes() == current.encoded(value))
    for value in (schema, graph):
        check_schema(value)
        checks.append('Valid Draft 2020-12 schema: ' + value['title'])
    check('Shared definitions identical', graph['$defs'] == defs)
    check('Graph metadata mirrors target', graph['x-haven'] == schema['x-haven'])
    check('Runtime baseline unchanged', hashlib.sha256((HERE / 'EntityData.review.schema.json').read_bytes()).hexdigest() ==
          'c62ca8f329d229101775158c61fdfce0b0874b0e00211820bea6fb10500c5e2f')

    # The 11.12 additions, exactly as commit 3460352 wrote them.
    check('Origin kind chat-mention appended last',
          defs['EntityRelationOriginKind']['enum'] == old_defs['EntityRelationOriginKind']['enum'] + ['chat-mention'])
    check('Interaction kind mention.observed appended last',
          defs['EntityRelationInteractionKind']['enum'] ==
          old_defs['EntityRelationInteractionKind']['enum'] + ['mention.observed'])
    event = defs['EntityRelationInteractionEvent']
    check('sourceChronicleRef is an optional string',
          event['properties']['sourceChronicleRef'] == current.SOURCE_REF_SCHEMA
          and 'sourceChronicleRef' not in event['required']
          and event['required'] == old_defs['EntityRelationInteractionEvent']['required'])
    swift = SWIFT.read_text()
    for token in ('case chatMention = "chat-mention"', 'case mentionObserved = "mention.observed"',
                  'public var sourceChronicleRef: String?'):
        check('Swift runtime still declares: ' + token, token in swift)

    restored = copy.deepcopy(schema)
    restored['$defs']['EntityRelationOriginKind']['enum'].remove('chat-mention')
    restored['$defs']['EntityRelationInteractionKind']['enum'].remove('mention.observed')
    del restored['$defs']['EntityRelationInteractionEvent']['properties']['sourceChronicleRef']
    restored['$defs']['ConferenceParticipantSlice'] = old_defs['ConferenceParticipantSlice']
    for field in ('title', 'description', '$comment', 'x-haven'):
        restored[field] = old_schema[field]
    check('Schema outside the two deltas unchanged', restored == old_schema)
    restored_example = copy.deepcopy(example)
    restored_example['conference'] = old_example['conference']
    check('Example outside conference unchanged', restored_example == old_example)

    slice_properties = defs['ConferenceParticipantSlice']['properties']
    old_properties = old_defs['ConferenceParticipantSlice']['properties']
    check('Slice changes only agenda and agendaChoices',
          set(slice_properties) == set(old_properties)
          and all(slice_properties[name] == old_properties[name]
                  for name in old_properties if name not in ('agenda', 'agendaChoices')))
    check('agenda.choices has the form agendaChoices had',
          slice_properties['agenda']['properties'] == {'choices': old_properties['agendaChoices']})
    deferred = schema['x-haven']['deferredDecisions']
    check('Deferred decisions: only the legacy-field note changed',
          {k: v for k, v in deferred.items() if k != 'conference.legacySliceFields'} ==
          {k: v for k, v in old_schema['x-haven']['deferredDecisions'].items()
           if k != 'conference.legacySliceFields'}
          and deferred['conference.legacySliceFields'] == current.LEGACY_NOTE)

    def accepted(label, data):
        check(label, not validation_errors(schema, data))

    def rejected(label, data):
        check(label, bool(validation_errors(schema, data)))

    key = current.previous.CONFERENCE_UUID
    accepted('Complete example validates', example)
    check('Example passes both reference checks',
          not current.previous.previous.reference_errors(example)
          and not current.previous.conference_reference_errors(example))
    check('Example keeps the chosen session, now in agenda.choices',
          example['conference'][key]['agenda'] == {'choices': old_example['conference'][key]['agendaChoices']}
          and 'agendaChoices' not in example['conference'][key])
    accepted('agenda.choices with a session uuid', {'conference': {key: {'agenda': {'choices': [SESSION]}}}})
    accepted('agenda without choices', {'conference': {key: {'agenda': {}}}})
    accepted('agenda with an extension key next to choices',
             {'conference': {key: {'agenda': {'choices': [], 'focusedTrackIDs': ['a']}}}})
    rejected('agendaChoices in a post', {'conference': {key: {'agendaChoices': [SESSION]}}})
    rejected('Empty agendaChoices in a post', {'conference': {key: {'agendaChoices': []}}})
    rejected('agenda.choices that is not a list', {'conference': {key: {'agenda': {'choices': SESSION}}}})
    rejected('agenda.choices with a value that is not a uuid',
             {'conference': {key: {'agenda': {'choices': ['session-1']}}}})

    # Mention events, checked against the definitions themselves.
    def with_defs(name):
        return {'$schema': schema['$schema'], '$ref': '#/$defs/' + name, '$defs': defs}

    check('Origin kind accepted by its definition',
          not validation_errors(with_defs('EntityRelationOriginKind'), 'chat-mention'))
    check('Interaction kind accepted by its definition',
          not validation_errors(with_defs('EntityRelationInteractionKind'), 'mention.observed'))
    check('Unknown origin kind still rejected',
          bool(validation_errors(with_defs('EntityRelationOriginKind'), 'chat-mentioned')))
    check('Unknown interaction kind still rejected',
          bool(validation_errors(with_defs('EntityRelationInteractionKind'), 'mention.seen')))
    old_event_schema = {'$schema': schema['$schema'], '$ref': '#/$defs/EntityRelationInteractionEvent',
                        '$defs': old_defs}
    mention = {
        'id': 'event-1', 'schema': 'haven.relation-interaction-event.v1',
        'relationID': current.previous.previous.RELATION, 'kind': 'mention.observed',
        'at': '2026-12-11T21:00:00Z', 'contentMode': 'metadata',
        'purposeRef': 'purpose://fictional.capture', 'sourceCell': 'cell:///Fictional',
        'sourceChronicleRef': 'chat-message-1'}
    event_schema = with_defs('EntityRelationInteractionEvent')
    check('Mention event with sourceChronicleRef accepted', not validation_errors(event_schema, mention))
    check('The same event was rejected before this step', bool(validation_errors(old_event_schema, mention)))
    check('Event without sourceChronicleRef still accepted', not validation_errors(
        event_schema, {k: v for k, v in mention.items() if k != 'sourceChronicleRef'}))
    check('sourceChronicleRef that is not a string rejected',
          bool(validation_errors(event_schema, {**mention, 'sourceChronicleRef': 7})))

    historical = historical_regressions()
    result = {
        'date': current.DATE, 'status': 'schema-and-reference-checks-passed',
        'checks': len(checks), 'passed': checks, 'validator': engine(),
        'historicalRegressionChecks': historical,
        'sha256': {name: hashlib.sha256((HERE / name).read_bytes()).hexdigest() for name in actual},
        'limitations': [
            'sourceChronicleRef: the schema checks only that it is a string. That it is a valid '
            'identifier and does not start with relation-event- is checked in Swift.',
            'agenda.choices is the target form. ConferenceAgendaCell stores savedSessionIDs today; '
            'no migration is done.',
            'No Swift implementation or real-data migration.'],
    }
    RESULT.write_bytes(current.encoded(result))
    print(json.dumps({k: result[k] for k in
                      ('status', 'checks', 'validator', 'historicalRegressionChecks')},
                     ensure_ascii=False))


if __name__ == '__main__':
    main()
