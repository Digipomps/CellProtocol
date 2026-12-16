"""Check the 21.11 conference step: scope, accepted and rejected shapes, old suites."""
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import apply_decisions_2026_11_21_conference as current
from target_validation import check_schema, engine, validation_errors

HERE = current.HERE
RESULT = HERE / 'TARGET-VALIDATION-2026-11-21-CONFERENCE.json'
ORG = '11111111-1111-4111-8111-000000000001'
MEMBER = '33333333-3333-4333-8333-00000000000a'
OTHER = '33333333-3333-4333-8333-00000000000b'


def historical_regressions():
    """The 18.11 suite asserts byte identity with its own target; run it on that target.

    The 18.11 validator compares the runtime baseline with `git show HEAD:`, so the
    temporary copy gets a one-commit repository holding the baseline file.
    """
    with tempfile.TemporaryDirectory(prefix='entitydata-conference-regression-') as temporary:
        directory = Path(temporary) / 'review'
        shutil.copytree(HERE, directory, ignore=shutil.ignore_patterns('__pycache__'))
        git = ['git', '-c', 'user.name=check', '-c', 'user.email=check@example.invalid']
        subprocess.run(['git', 'init', '-q'], cwd=directory, check=True)
        subprocess.run(['git', 'add', 'EntityData.review.schema.json'], cwd=directory, check=True)
        subprocess.run(git + ['commit', '-q', '-m', 'baseline'], cwd=directory, check=True)
        for script in ('apply_decisions_2026_11_18_entity_register.py',
                       'validate_decisions_2026_11_18_entity_register.py'):
            result = subprocess.run([sys.executable, '-B', script], cwd=directory,
                                    capture_output=True, text=True, env=os.environ.copy())
            if result.returncode:
                raise RuntimeError(script + '\n' + result.stdout + result.stderr)
        result = json.loads((directory / 'TARGET-VALIDATION-2026-11-18-ENTITY-REGISTER.json').read_text())
        return {**result['historicalRegressionChecks'], '2026-11-18-ENTITY-REGISTER': result['checks']}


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

    def accepted(label, data):
        check(label, not validation_errors(schema, data))

    def rejected(label, data):
        check(label, bool(validation_errors(schema, data)))

    for name, value in current.build_artifacts().items():
        check('Reproducible bytes: ' + name, (HERE / name).read_bytes() == current.encoded(value))
    for value in (schema, graph):
        check_schema(value)
        checks.append('Valid Draft 2020-12 schema: ' + value['title'])
    check('Shared definitions identical', graph['$defs'] == schema['$defs'])
    check('Graph metadata mirrors target', graph['x-haven'] == schema['x-haven'])
    check('Runtime baseline unchanged', hashlib.sha256((HERE / 'EntityData.review.schema.json').read_bytes()).hexdigest() ==
          'c62ca8f329d229101775158c61fdfce0b0874b0e00211820bea6fb10500c5e2f')

    restored = copy.deepcopy(schema)
    del restored['dependentRequired']
    del restored['$defs']['ConferenceParticipantSlice']
    del restored['$defs']['WithoutEmbeddedRepresentation']
    del restored['properties']['groups']['additionalProperties']['properties']['admins']
    for name in current.TEMPLATE_ROOTS:
        del restored['properties'][name]
    restored['properties']['conference'] = old_schema['properties']['conference']
    for field in ('title', 'description', '$comment', 'x-haven'):
        restored[field] = old_schema[field]
    check('Schema outside the conference deltas unchanged', restored == old_schema)
    restored_example = copy.deepcopy(example)
    restored_example['conference'] = old_example['conference']
    check('Previous example data unchanged', restored_example == old_example)
    old_slice = old_schema['properties']['conference']['additionalProperties']
    slice_properties = schema['$defs']['ConferenceParticipantSlice']['properties']
    check('Slice keeps the twelve earlier fields and adds five',
          set(slice_properties) == current.LEGACY_SLICE_FIELDS | current.NEW_SLICE_FIELDS
          and all(slice_properties[name] == old_slice['properties'][name] for name in current.LEGACY_SLICE_FIELDS))

    key = current.CONFERENCE_UUID
    accepted('Complete example validates', example)
    accepted('Empty EntityData accepted', {})
    accepted('Two conferences', {'conference': {
        key: {'role': 'participant'}, current.SESSION_UUID: {'role': 'speaker'}}})
    accepted('Cell reference to representation',
             {'conference': {key: {'entityRepresentationRefs': ['cell:///' + MEMBER]}}})
    accepted('Extension key in a post', {'conference': {key: {'fictionalExtension': {'a': 1}}}})
    accepted('Earlier field inside a keyed post', {'conference': {key: {'agenda': {'x': 1}}}})
    accepted('Proof ref as path, as in contract fixture 11',
             {'conference': {key: {'proofRefs': ['proofs.credentials.c1']}}})
    rejected('Proof ref that is neither uuid nor path', {'conference': {key: {'proofRefs': ['c1']}}})
    rejected('Unkeyed slice', {'conference': {'role': 'participant'}})
    for field in sorted(current.LEGACY_SLICE_FIELDS):
        rejected('Earlier field directly under conference: ' + field, {'conference': {field: {}}})
    node = {'type': 'EntityRepresentation', 'name': 'Fiktiv'}
    for label, post in [
        ('key entityRepresentation', {'entityRepresentation': {}}),
        ('key entityRepresentations', {'entityRepresentations': []}),
        ('typed object', {'contact': node}),
        ('typed object nested in list', {'extra': [{'inner': node}]}),
        ('post is itself a representation', node),
        ('nested key', {'extra': {'entityRepresentation': {}}}),
    ]:
        rejected('Embedded representation rejected: ' + label, {'conference': {key: post}})
    rejected('Reference that is neither uuid nor cell',
             {'conference': {key: {'entityRepresentationRefs': ['Ola']}}})

    organizer = {'members': [MEMBER, OTHER], 'admins': [MEMBER]}
    accepted('Organizer group with admins', {'groups': {ORG: organizer}})
    check('Separate check rejects admin who is not a member', bool(current.conference_reference_errors(
        {'groups': {ORG: {**organizer, 'members': [OTHER]}}})))
    check('Separate check rejects unknown proof ref', bool(current.conference_reference_errors(
        {'conference': {key: {'proofRefs': [MEMBER]}}})))
    check('Separate check rejects unknown entity ref', bool(current.conference_reference_errors(
        {'entities': {}, 'conference': {key: {'entityRepresentationRefs': [MEMBER]}}})))
    check('Separate check accepts a cell ref', not current.conference_reference_errors(
        {'conference': {key: {'entityRepresentationRefs': ['cell:///' + MEMBER]}}}))
    check('Example passes both reference checks', not current.previous.reference_errors(example)
          and not current.conference_reference_errors(example))

    template = {'ref': '8d3e2a61-6b1f-4c1e-9f5e-2c0b7a4d0001', 'version': '0.1.0'}
    event = {'ownedBy': ORG, 'name': 'Konferanse 1', 'startsAt': '2027-08-10T08:00:00Z',
             'purposes': {'root': {'title': 'Fiktivt'}}}
    accepted('Event with owner and template', {'event': event, 'template': template,
                                               'surfaces': {}, 'project': {'milestones': {}}})
    rejected('Event without owner', {'event': {'name': 'x'}, 'template': template})
    rejected('Event without template', {'event': event})
    rejected('Template without version', {'event': event, 'template': {'ref': template['ref']}})

    historical = historical_regressions()
    result = {
        'date': current.DATE, 'status': 'schema-and-reference-checks-passed',
        'checks': len(checks), 'passed': checks, 'validator': engine(),
        'historicalRegressionChecks': historical,
        'sha256': {name: hashlib.sha256((HERE / name).read_bytes()).hexdigest() for name in actual},
        'limitations': list(current.DEFERRED.values()) + [
            'JSON Schema cannot detect event.partOf cycles or unknown template versions.',
            'No Swift implementation or real-data migration.'],
    }
    RESULT.write_bytes(current.encoded(result))
    print(json.dumps({k: result[k] for k in
                      ('status', 'checks', 'validator', 'historicalRegressionChecks')},
                     ensure_ascii=False))


if __name__ == '__main__':
    main()
