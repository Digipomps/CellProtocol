"""Check the storage contract step and rerun the older suites on their own targets."""
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import apply_decisions_2026_12_22_storage_contract as current
from target_validation import check_schema, engine, validation_errors

HERE = current.HERE
RESULT = HERE / 'TARGET-VALIDATION-2026-12-22-STORAGE-CONTRACT.json'
SOURCES = HERE.parent.parent / 'Sources/CellBase/PurposeAndInterest'
# What the previous suites read from the Swift tree, two levels above the review folder.
SWIFT_FOR_REGRESSIONS = ('Sources/CellBase/PersistingCells/EntityRelationRecordV1.swift',
                         'Sources/CellBase/PurposeAndInterest/Protocols.swift',
                         'Sources/CellBase/PurposeAndInterest/Weight.swift')


def historical_regressions():
    """The weighted-reference suite asserts byte identity with its own target; run it there."""
    with tempfile.TemporaryDirectory(prefix='entitydata-storage-regression-') as temporary:
        directory = Path(temporary) / 'Docs' / 'review'
        shutil.copytree(HERE, directory, ignore=shutil.ignore_patterns('__pycache__'))
        for swift in SWIFT_FOR_REGRESSIONS:
            (Path(temporary) / swift).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(HERE.parent.parent / swift, Path(temporary) / swift)
        for script in ('apply_decisions_2026_12_15_weighted_entity_ref.py',
                       'validate_decisions_2026_12_15_weighted_entity_ref.py'):
            result = subprocess.run([sys.executable, '-B', script], cwd=directory,
                                    capture_output=True, text=True, env=os.environ.copy())
            if result.returncode:
                raise RuntimeError(script + '\n' + result.stdout + result.stderr)
        result = json.loads((directory / 'TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json').read_text())
        return {**result['historicalRegressionChecks'], '2026-12-15-WEIGHTED-ENTITY-REF': result['checks']}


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
    old_graph = before['EntityRepresentation.v2.schema.json']
    old_example = before['EntityData.v2.example.json']
    defs, old_defs = schema['$defs'], old_schema['$defs']
    new_defs = (current.EDGE, current.PLACEMENT, current.SIGNAL, current.POLICY, current.CONTRACT)

    for name, value in current.build_artifacts().items():
        check('Reproducible bytes: ' + name, (HERE / name).read_bytes() == current.encoded(value))
    for value in (schema, graph):
        check_schema(value)
        checks.append('Valid Draft 2020-12 schema: ' + value['title'])
    check('Shared definitions identical', graph['$defs'] == defs)
    check('Graph metadata mirrors target', graph['x-haven'] == schema['x-haven'])
    check('Runtime baseline unchanged', hashlib.sha256((HERE / 'EntityData.review.schema.json').read_bytes()).hexdigest() ==
          'c62ca8f329d229101775158c61fdfce0b0874b0e00211820bea6fb10500c5e2f')
    check('Decision document present', (HERE / current.DECISION_DOCUMENT).is_file())

    # The weight this mirrors, as the Swift source declares it.
    protocols = (SOURCES / 'Protocols.swift').read_text()
    for label, token in [('protocol Weighted', 'public protocol Weighted: Codable {'),
                         ('Weighted.weight', 'var weight: Double { set get }'),
                         ('Weighted.reference', 'var reference: String?  { set get }')]:
        check('Swift source declares: ' + label, token in protocols)

    # Deferred decision gone, recorded as decided, in both generated schemas.
    for label, value, old in (('EntityData', schema, old_schema), ('EntityRepresentation', graph, old_graph)):
        check(label + ': deferred decision was present before',
              old['x-haven']['deferredDecisions'].get(current.DEFERRED_KEY) == current.DEFERRED_TEXT)
        check(label + ': deferred decision removed',
              current.DEFERRED_KEY not in value['x-haven']['deferredDecisions'])
        check(label + ': decision recorded with pointer to the document',
              value['x-haven']['storageContractDecision'] == current.DECIDED_NOTE
              and value['x-haven']['storageContractDecision']['decisionSource'] == current.DECISION_DOCUMENT)
    deferred, old_deferred = schema['x-haven']['deferredDecisions'], old_schema['x-haven']['deferredDecisions']
    check('Deferred decisions: only the storage contract removed',
          deferred == {k: v for k, v in old_deferred.items() if k != current.DEFERRED_KEY})
    check('Other x-haven metadata unchanged apart from dates',
          {k: v for k, v in schema['x-haven'].items()
           if k not in ('deferredDecisions', 'storageContractDecision', 'asOf', 'decisionsAsOf')} ==
          {k: v for k, v in old_schema['x-haven'].items()
           if k not in ('deferredDecisions', 'asOf', 'decisionsAsOf')})

    # Definitions and required fields.
    for name in new_defs:
        check('Definition exists: ' + name, name in defs and name not in old_defs)
    check('Placement requires family, accessLevel, authority, epoch',
          defs[current.PLACEMENT]['required'] == ['family', 'accessLevel', 'authority', 'epoch']
          and defs[current.PLACEMENT]['additionalProperties'] is False)
    check('Placement access levels', defs[current.PLACEMENT]['properties']['accessLevel']['enum'] ==
          ['device-only', 'owner-devices', 'always-available', 'shared-by-agreement'])
    check('Move signal requires family, from, to, reason, count, window',
          defs[current.SIGNAL]['required'] == ['family', 'from', 'to', 'reason', 'count', 'windowStart', 'windowEnd']
          and defs[current.SIGNAL]['additionalProperties'] is False)
    check('Move policy requires id and mode, modes as decided',
          defs[current.POLICY]['required'] == ['id', 'mode']
          and defs[current.POLICY]['properties']['mode']['enum'] == ['ask-first', 'auto-own-placements', 'always-ask'])
    check('Placement edge uses the same weight type as WeightOfEntityRepresentation',
          defs[current.EDGE]['properties']['weight'] == old_defs['WeightOfEntityRepresentation']['properties']['weight']
          and defs[current.EDGE]['required'] == ['weight', 'reference'])
    check('Root storageContract added, not required',
          schema['properties'][current.ROOT] == {'$ref': '#/$defs/' + current.CONTRACT}
          and current.ROOT not in schema.get('required', []))

    restored = copy.deepcopy(schema)
    for name in new_defs:
        del restored['$defs'][name]
    del restored['properties'][current.ROOT]
    for field in ('$comment', 'x-haven', 'title'):
        restored[field] = old_schema[field]
    check('Schema outside the storage-contract deltas unchanged', restored == old_schema)
    stripped = copy.deepcopy(example)
    del stripped[current.ROOT]
    check('Example differs only in storageContract', stripped == old_example)

    family = current.EXAMPLE_FAMILY

    def with_contract(change):
        data = copy.deepcopy(example)
        change(data[current.ROOT])
        return data

    def placement(contract):
        return contract['placements'][family]

    def accepted(label, change):
        check(label, not validation_errors(schema, with_contract(change)))

    def rejected(label, change):
        check(label, bool(validation_errors(schema, with_contract(change))))

    def rule_rejected(label, change):
        data = with_contract(change)
        check(label, not validation_errors(schema, data) and bool(current.reference_errors(data)))

    signal = {'family': family, 'from': current.EXAMPLE_AUTHORITY, 'to': current.EXAMPLE_REPLICA,
              'reason': 'source-unavailable', 'count': 1,
              'windowStart': '2026-12-18T20:00:00Z', 'windowEnd': '2026-12-18T21:00:00Z'}

    check('Complete example validates', not validation_errors(schema, example))
    check('Example passes the reference checks', not current.reference_errors(example))
    check('Example has no personal data: endpoints are example hosts',
          all(e['reference'].startswith('cell://') and '.example/' in e['reference']
              for e in [placement(example[current.ROOT])['authority']] + placement(example[current.ROOT])['replicas']))
    check('Example without storageContract still valid (not required)',
          not validation_errors(schema, old_example))
    accepted('Empty storageContract', lambda c: c.clear())
    accepted('Move signal without values', lambda c: c['moveSignals'].append(dict(signal)))
    accepted('Cache with TTL', lambda c: placement(c).setdefault('caches', []).append(
        {'reference': 'cell://cache.example/entity/relations', 'ttlSeconds': 3600}))
    accepted('Locked weights and head hash', lambda c: placement(c).update(weightLocked=True, headHash='abc123'))
    rejected('Two authorities in one placement', lambda c: placement(c).update(authority=[
        {'weight': 1.0, 'reference': current.EXAMPLE_AUTHORITY},
        {'weight': 0.9, 'reference': current.EXAMPLE_REPLICA}]))
    rejected('Placement without authority', lambda c: placement(c).pop('authority'))
    rejected('Placement without epoch', lambda c: placement(c).pop('epoch'))
    rejected('Negative epoch', lambda c: placement(c).update(epoch=-1))
    rejected('Access level outside the enum', lambda c: placement(c).update(accessLevel='everywhere'))
    rejected('Authority without weight', lambda c: placement(c).update(authority={'reference': current.EXAMPLE_AUTHORITY}))
    rejected('Inline value on a placement edge', lambda c: placement(c).update(
        authority={'weight': 1.0, 'reference': current.EXAMPLE_AUTHORITY, 'value': {'name': 'Fiktiv'}}))
    rejected('Unknown placement field', lambda c: placement(c).update(syncToAll=True))
    rejected('Cache without TTL', lambda c: placement(c).update(caches=[{'reference': 'cell://cache.example/x'}]))
    rejected('Cache with TTL zero', lambda c: placement(c).update(
        caches=[{'reference': 'cell://cache.example/x', 'ttlSeconds': 0}]))
    rejected('Move signal with a value field', lambda c: c['moveSignals'].append({**signal, 'value': {'name': 'Fiktiv'}}))
    rejected('Move signal with another reason', lambda c: c['moveSignals'].append({**signal, 'reason': 'faster'}))
    rejected('Move signal with count zero', lambda c: c['moveSignals'].append({**signal, 'count': 0}))
    rejected('Move signal with a window that is not a date-time',
             lambda c: c['moveSignals'].append({**signal, 'windowStart': 'i går'}))
    rejected('Move policy with an unknown mode', lambda c: c['movePolicies'][current.EXAMPLE_POLICY].update(mode='never'))
    rejected('Unknown key in storageContract', lambda c: c.update(replicasEverywhere=True))
    rule_rejected('Schema accepts but rules reject: family differs from its key',
                  lambda c: placement(c).update(family='entities'))
    rule_rejected('Schema accepts but rules reject: unknown movePolicyRef',
                  lambda c: placement(c).update(movePolicyRef='missing'))
    rule_rejected('Schema accepts but rules reject: two default policies',
                  lambda c: c['movePolicies'].update(other={'id': 'other', 'mode': 'always-ask', 'default': True}))
    rule_rejected('Schema accepts but rules reject: window ends before it starts',
                  lambda c: c['moveSignals'].append({**signal, 'windowStart': '2026-12-18T22:00:00Z'}))

    historical = historical_regressions()
    result = {
        'date': current.DATE, 'status': 'schema-and-reference-checks-passed',
        'checks': len(checks), 'passed': checks, 'validator': engine(),
        'historicalRegressionChecks': historical,
        'sha256': {name: hashlib.sha256((HERE / name).read_bytes()).hexdigest() for name in actual},
        'limitations': [
            'Decision rule 2 (overlapping families, longest prefix wins and stated explicitly) is not '
            'checked: the target has no field for it yet.',
            'Decision rule 3 (a placement must be able to meet its accessLevel) and rule 4 (references '
            'within the owner\'s entity or behind an Agreement) need runtime facts and are not checked.',
            'Reads from copies (role, sourceRevision, ageSeconds), tombstones, basedOnHeadHash and the '
            'typed unavailable/conflict answers (decision §4–§6) are runtime behavior, not EntityData '
            'fields, and are not in this target.',
            'No Swift implementation or real-data migration.'],
    }
    RESULT.write_bytes(current.encoded(result))
    print(json.dumps({k: result[k] for k in
                      ('status', 'checks', 'validator', 'historicalRegressionChecks')},
                     ensure_ascii=False))


if __name__ == '__main__':
    main()
