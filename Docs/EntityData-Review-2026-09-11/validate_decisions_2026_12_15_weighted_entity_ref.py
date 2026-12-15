"""Check the weighted entity reference step and rerun the older suites on their own targets."""
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import apply_decisions_2026_12_15_weighted_entity_ref as current
from target_validation import check_schema, engine, validation_errors

HERE = current.HERE
RESULT = HERE / 'TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json'
SOURCES = HERE.parent.parent / 'Sources/CellBase/PurposeAndInterest'
UNKNOWN = '99999999-9999-4999-8999-999999999999'


def historical_regressions():
    """The mentions/agenda suite asserts byte identity with its own target; run it there."""
    with tempfile.TemporaryDirectory(prefix='entitydata-weighted-regression-') as temporary:
        directory = Path(temporary) / 'Docs' / 'review'
        shutil.copytree(HERE, directory, ignore=shutil.ignore_patterns('__pycache__'))
        # That suite reads the Swift source two levels up.
        swift = 'Sources/CellBase/PersistingCells/EntityRelationRecordV1.swift'
        (Path(temporary) / swift).parent.mkdir(parents=True)
        shutil.copy(HERE.parent.parent / swift, Path(temporary) / swift)
        for script in ('apply_decisions_2026_12_15_mentions_agenda.py',
                       'validate_decisions_2026_12_15_mentions_agenda.py'):
            result = subprocess.run([sys.executable, '-B', script], cwd=directory,
                                    capture_output=True, text=True, env=os.environ.copy())
            if result.returncode:
                raise RuntimeError(script + '\n' + result.stdout + result.stderr)
        result = json.loads((directory / 'TARGET-VALIDATION-2026-12-15-MENTIONS-AGENDA.json').read_text())
        return {**result['historicalRegressionChecks'], '2026-12-15-MENTIONS-AGENDA': result['checks']}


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

    # The mechanism this mirrors, as the Swift source declares it.
    protocols = (SOURCES / 'Protocols.swift').read_text()
    weight = (SOURCES / 'Weight.swift').read_text()
    for label, token, text in [
        ('protocol Weighted', 'public protocol Weighted: Codable {', protocols),
        ('Weighted.weight', 'var weight: Double { set get }', protocols),
        ('Weighted.reference', 'var reference: String?  { set get }', protocols),
        ('PerspectiveNode.entities is weighted', 'var entities: [Weighted] { get set }', protocols),
        ('Weight<T> is the Weighted implementation',
         'public struct Weight<T: PerspectiveNode & Codable> :  Weighted, Codable {', weight),
        ('Weight encodes reference-only for a registered node',
         'try container.encode(ref, forKey: .reference)', weight),
    ]:
        check('Swift source declares: ' + label, token in text)

    restored = copy.deepcopy(schema)
    del restored['$defs'][current.DEFINITION]
    for name in ('EntityRelationSubject', 'EntityRelationRecord'):
        restored['$defs'][name] = old_defs[name]
    for field in ('$comment', 'x-haven'):
        restored[field] = old_schema[field]
    check('Schema outside the weighted-reference deltas unchanged', restored == old_schema)
    subject, old_subject = defs['EntityRelationSubject'], old_defs['EntityRelationSubject']
    check('Subject changes only entityRef and its description',
          subject['required'] == old_subject['required']
          and {k: v for k, v in subject['properties'].items() if k != 'entityRef'} ==
          {k: v for k, v in old_subject['properties'].items() if k != 'entityRef'}
          and subject['properties']['entityRef'] == {'$ref': '#/$defs/' + current.DEFINITION})
    record, old_record = defs['EntityRelationRecord'], old_defs['EntityRelationRecord']
    check('Record changes only its description',
          {k: v for k, v in record.items() if k != 'description'} ==
          {k: v for k, v in old_record.items() if k != 'description'}
          and current.OLD_RECORD_SENTENCE not in record['description']
          and current.NEW_RECORD_SENTENCE in record['description'])
    deferred, old_deferred = schema['x-haven']['deferredDecisions'], old_schema['x-haven']['deferredDecisions']
    check('Deferred decisions: only the relation-weight note changed',
          {k: v for k, v in deferred.items() if k != 'relations.records.perspectiveEdges'} ==
          {k: v for k, v in old_deferred.items() if k != 'relations.records.perspectiveEdges'}
          and deferred['relations.records.perspectiveEdges'] == current.EDGES_NOTE)
    check('Other x-haven metadata unchanged',
          {k: v for k, v in schema['x-haven'].items() if k != 'deferredDecisions'} ==
          {k: v for k, v in old_schema['x-haven'].items() if k != 'deferredDecisions'})
    edge = defs[current.DEFINITION]
    shared = defs['WeightOfEntityRepresentation']['properties']
    check('Edge uses the same weight type as WeightOfEntityRepresentation',
          edge['properties']['weight'] == shared['weight']
          and edge['properties']['reference']['type'] == shared['reference']['type'])

    relation = current.register_step.RELATION
    entity = old_example['relations']['records'][relation]['subject']['entityRef']
    flattened = copy.deepcopy(example)
    flattened['relations']['records'][relation]['subject']['entityRef'] = entity
    check('Example differs only in the weighted reference', flattened == old_example)
    check('Example keeps the same entity, now weighted',
          example['relations']['records'][relation]['subject']['entityRef'] ==
          {'weight': current.EXAMPLE_WEIGHT, 'reference': entity})

    def with_ref(value):
        data = copy.deepcopy(example)
        data['relations']['records'][relation]['subject']['entityRef'] = value
        return data

    def accepted(label, value):
        check(label, not validation_errors(schema, with_ref(value)))

    def rejected(label, value):
        check(label, bool(validation_errors(schema, with_ref(value))))

    check('Complete example validates', not validation_errors(schema, example))
    check('Example passes the reference checks', not current.reference_errors(example))
    accepted('Weight and reference', {'weight': 0.25, 'reference': entity})
    accepted('Weight zero', {'weight': 0, 'reference': entity})
    accepted('Extension key on the edge', {'weight': 1, 'reference': entity, 'fictionalExtension': 'x'})
    rejected('Bare uuid string, the 18.11 form', entity)
    rejected('Reference without weight', {'reference': entity})
    rejected('Weight without reference', {'weight': 1})
    rejected('Weight that is not a number', {'weight': 'high', 'reference': entity})
    rejected('Reference that is not a uuid', {'weight': 1, 'reference': 'Ola'})
    rejected('Inline value on the edge', {'weight': 1, 'reference': entity, 'value': {'name': 'Fiktiv'}})
    rejected('Inline value instead of reference', {'weight': 1, 'value': {'name': 'Fiktiv'}})
    rejected('Null', None)
    missing = copy.deepcopy(example)
    del missing['relations']['records'][relation]['subject']['entityRef']
    check('Relation without entityRef rejected', bool(validation_errors(schema, missing)))
    unknown = with_ref({'weight': 1, 'reference': UNKNOWN})
    check('Schema accepts but references reject: unknown entity uuid',
          not validation_errors(schema, unknown) and bool(current.reference_errors(unknown)))

    historical = historical_regressions()
    result = {
        'date': current.DATE, 'status': 'schema-and-reference-checks-passed',
        'checks': len(checks), 'passed': checks, 'validator': engine(),
        'historicalRegressionChecks': historical,
        'sha256': {name: hashlib.sha256((HERE / name).read_bytes()).hexdigest() for name in actual},
        'limitations': [
            'Weight.reference is resolved in Swift on the node reference held by Perspective. That '
            'it is the entity uuid in entities is not contracted.',
            'The role of subject.perspectiveRef is not described.',
            'The range of weight is not set; the schema accepts any number, as Swift does.',
            'EntityRelationRecordV1.subject.entityRef is still a plain optional string in Swift. '
            'No Swift implementation or real-data migration.'],
    }
    RESULT.write_bytes(current.encoded(result))
    print(json.dumps({k: result[k] for k in
                      ('status', 'checks', 'validator', 'historicalRegressionChecks')},
                     ensure_ascii=False))


if __name__ == '__main__':
    main()
