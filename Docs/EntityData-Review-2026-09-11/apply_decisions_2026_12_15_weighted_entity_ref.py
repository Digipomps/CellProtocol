"""Kjetil's decision 15.12.2026: a relation's reference to its entity is a Weighted.

Documentation target only. No Swift or runtime behavior changes.

The weight on a relation comes from `Weighted` (CellBase/PurposeAndInterest/Protocols.swift):
an edge with `weight` and either an inline `value` or a `reference`. `Weight<EntityRepresentation>`
already encodes reference-only when the node is in the register. So
`relations.records.<rel>.subject.entityRef` becomes that edge, `{weight, reference}`, where
`reference` is the entity uuid in `entities`. An inline `value` is rejected, because no
EntityRepresentation lives under a relation (21.11).

This replaces the 18.11 wording that called relation weights an unwritten contract.
"""
import copy

import apply_decisions_2026_12_15_mentions_agenda as previous
from target_validation import check_schema, validate

HERE = previous.HERE
require, expect, add, replace, encoded = (
    previous.require, previous.expect, previous.add, previous.replace, previous.encoded)
conference_step = previous.previous
register_step = conference_step.previous
UUID_PATTERN = conference_step.UUID_PATTERN
STEP = 'apply_decisions_2026_12_15_weighted_entity_ref.py'
VALIDATOR = 'validate_decisions_2026_12_15_weighted_entity_ref.py'
DATE = '2026-12-15'
DECISION_DOCUMENT = 'BESLUTNING-VEKTET-ENTITETSREFERANSE-2026-12-15.md'
DEFINITION = 'WeightedEntityReference'
SUBJECT = ('$defs', 'EntityRelationSubject')
RECORD = ('$defs', 'EntityRelationRecord')
EXAMPLE_WEIGHT = 0.5
OLD_RECORD_SENTENCE = 'Relasjonsspesifikke kanter og vekter er en åpen kontrakt.'
NEW_RECORD_SENTENCE = (
    'Relasjonens vekt ligger på kanten subject.entityRef, som er en Weighted (vekt og referanse). '
    'Besluttet 15.12.2026.')
EDGES_NOTE = (
    'Besluttet 15.12.2026: vekten kommer fra Weighted. subject.entityRef er en Weighted med weight '
    'og reference til entities.<uuid>, uten innebygd value. Fortsatt åpent: at Weight.reference i '
    'Swift slås opp på entitets-uuid er ikke kontraktfestet (i dag nodens reference i Perspective), '
    'rollen til subject.perspectiveRef er ikke beskrevet, og vektens verdiområde er ikke fastsatt.')
SUBJECT_NOTE = (
    'entityRef er den persisterte, vektede kanten (Weighted) til entiteten. Øvrige felt er beholdt '
    'som mulige avledede sammendrag, til vurdering; ingen separat autoritativ kontaktprofil.')


def weighted_reference():
    return {
        'type': 'object',
        'title': 'Weighted entity reference',
        'description': 'Weight<EntityRepresentation> i referanseform: weight og reference til en '
                       'entitet i entities. Samme kant som WeightOfEntityRepresentation, men uten '
                       'innebygd value, fordi ingen EntityRepresentation ligger under en relasjon. '
                       'Lagres bare fra relasjon til entitet; motsatt retning bygges ved dekoding, '
                       'i minnet. Vekt er ikke en sannsynlighet eller et Grant. Besluttet '
                       '15.12.2026, ikke implementert i Swift.',
        'properties': {
            'weight': {'type': 'number'},
            'reference': {'type': 'string', 'pattern': UUID_PATTERN, 'maxLength': 36,
                          'description': 'Entitets-uuid i entities.'},
            'value': False,
        },
        'required': ['weight', 'reference'],
        'additionalProperties': True,
        'x-haven': {'status': 'decided-target',
                    'source': 'CellProtocol/Sources/CellBase/PurposeAndInterest/Weight.swift'},
    }


def target_schema(input_schema):
    s = copy.deepcopy(input_schema)
    expect(require(s, 'x-haven', 'decisionsAsOf'), previous.DATE, 'decisionsAsOf')
    old = require(s, *SUBJECT, 'properties', 'entityRef')
    expect(require(old, 'type'), 'string', 'subject/entityRef/type')
    expect(require(old, 'pattern'), UUID_PATTERN, 'subject/entityRef/pattern')
    expect('entityRef' in require(s, *SUBJECT, 'required'), True, 'subject/required')
    # The weight edge type this mirrors must exist and carry weight plus value-or-reference.
    expect(set(require(s, '$defs', 'WeightOfEntityRepresentation', 'properties')),
           {'weight', 'value', 'reference'}, 'WeightOfEntityRepresentation/properties')
    add(require(s, '$defs'), DEFINITION, weighted_reference(), '$defs')
    replace(s, SUBJECT + ('properties', 'entityRef'), {'$ref': '#/$defs/' + DEFINITION})
    replace(s, SUBJECT + ('description',), SUBJECT_NOTE)
    description = require(s, *RECORD, 'description')
    if description.count(OLD_RECORD_SENTENCE) != 1:
        raise ValueError('record/description: unexpected input')
    replace(s, RECORD + ('description',), description.replace(OLD_RECORD_SENTENCE, NEW_RECORD_SENTENCE))
    replace(s, ('x-haven', 'deferredDecisions', 'relations.records.perspectiveEdges'), EDGES_NOTE)
    replace(s, ('$comment',),
            'Bygges av ' + STEP + ' etter 16.09-, 22.09-, 23.09-, undergruppe-, skill-, '
            'entitetsregister-, konferanse- og omtale/agenda-stegene. Runtime-grunnlaget er urørt.')
    return s


def transform_data(input_data):
    d = copy.deepcopy(input_data)
    for record in require(d, 'relations', 'records').values():
        reference = require(record, 'subject', 'entityRef')
        expect(isinstance(reference, str), True, 'example/subject/entityRef')
        replace(record, ('subject', 'entityRef'), {'weight': EXAMPLE_WEIGHT, 'reference': reference})
    return d


def reference_errors(data):
    """The earlier reference checks, reading the entity uuid from the weighted edge."""
    flat = copy.deepcopy(data)
    for record in flat.get('relations', {}).get('records', {}).values():
        record['subject']['entityRef'] = record['subject']['entityRef']['reference']
    return register_step.reference_errors(flat) + conference_step.conference_reference_errors(flat)


def build_artifacts():
    artifacts = previous.build_artifacts()
    manifest = require(artifacts, 'current-review.json')
    schema_name = require(manifest, 'schema')
    graph_name = require(manifest, 'graphSchema')
    example_name = require(manifest, 'example')
    s = target_schema(require(artifacts, schema_name))
    data = transform_data(require(artifacts, example_name))
    graph = copy.deepcopy(require(artifacts, graph_name))
    replace(graph, ('$defs',), copy.deepcopy(require(s, '$defs')))
    replace(graph, ('x-haven',), copy.deepcopy(require(s, 'x-haven')))
    replace(manifest, ('buildSteps',), require(manifest, 'buildSteps') + [STEP])
    for key, value in {'latestDecisions': DECISION_DOCUMENT,
                       'buildCommand': 'python -B ' + STEP,
                       'validationCommand': 'python -B ' + VALIDATOR}.items():
        replace(manifest, (key,), value)
    for schema in (s, graph):
        check_schema(schema)
    validate(s, data)
    errors = reference_errors(data)
    if errors:
        raise ValueError('; '.join(errors))
    artifacts[schema_name], artifacts[graph_name], artifacts[example_name] = s, graph, data
    return artifacts


def main():
    artifacts = build_artifacts()
    for name, value in artifacts.items():
        (HERE / name).write_bytes(encoded(value))
    print('... -> omtaler og agenda -> vektet entitetsreferanse: bygget og validert. Ingen Swift-endringer.')


if __name__ == '__main__':
    main()
