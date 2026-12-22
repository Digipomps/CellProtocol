"""Kjetil's decision 18.12.2026: the storage contract for entity data (`entities.storageContract`).

Documentation target only. No Swift or runtime behavior changes.

Kjetil, 18.12.2026 14:08: «Entitydata er en distribuert database - alt skal ikke synkes til alle
scaffolds jeg har utvidet til. Det dataene kan ligge hvor som helst og ha en source of truth -
caching er lov - entitetsdataene må organiseres ut ifra hvilket nivå av tilgang brukeren trenger
til dem.» At G1 (18:13): «… tanken med keypaths er at de kan resolve til en annen celle og det
gjøres lazy og semiflyktig.» At G2 (21:50): «Hust at keypaths resolves rekursift nedover og sender
videre nedover den delen av path-en som ikke er konsumert. se set/get i GeneralCell»

The owner's entity gets a root `storageContract` with three parts (decision §3 and §6):
`placements.<family>` says where the one source of truth, the admitted replicas and the derived
caches of a keypath family live, with an access level; `moveSignals[]` records that an
alternative with higher weight answered while the source of truth was unavailable, without any
data values; `movePolicies.<id>` holds the owner's move policy, by default ask first.

A placement edge has the shape of `Weighted` (CellBase/PurposeAndInterest/Protocols.swift),
`{weight, reference}`, but its reference is a cell endpoint, not an entity uuid, so it gets its
own definition next to WeightedEntityReference. The deferred decision `entities.storageContract`
is removed and recorded as decided.
"""
import copy

import apply_decisions_2026_12_15_weighted_entity_ref as previous
from target_validation import check_schema, validate

HERE = previous.HERE
require, expect, add, replace, encoded = (
    previous.require, previous.expect, previous.add, previous.replace, previous.encoded)
STEP = 'apply_decisions_2026_12_22_storage_contract.py'
VALIDATOR = 'validate_decisions_2026_12_22_storage_contract.py'
DATE = '2026-12-22'
DECIDED = '2026-12-18'
DECISION_DOCUMENT = 'BESLUTNING-LAGRINGSKONTRAKT-2026-12-18.md'
DEFERRED_KEY = 'entities.storageContract'
DEFERRED_TEXT = 'Replikaer på iPhone, iPad, Mac og sky; valg av replika, synk og konflikt. Ikke skrevet.'
ROOT = 'storageContract'
EDGE = 'WeightedPlacementReference'
PLACEMENT = 'EntityStoragePlacement'
SIGNAL = 'EntityPlacementMoveSignal'
POLICY = 'EntityMovePolicy'
CONTRACT = 'EntityStorageContract'
ACCESS_LEVELS = ['device-only', 'owner-devices', 'always-available', 'shared-by-agreement']
POLICY_MODES = ['ask-first', 'auto-own-placements', 'always-ask']
MOVE_REASONS = ['source-unavailable']
TITLE = 'løpende målmodell etter beslutningene 18. desember 2026'
DECIDED_NOTE = {
    'status': 'decided-target',
    'decided': DECIDED,
    'decisionSource': DECISION_DOCUMENT,
    'replacesDeferredDecision': DEFERRED_KEY,
    'schema': '#/$defs/' + CONTRACT,
    'note': 'Rotnøkkelen storageContract i eierens entitet, ikke under entities (der nøklene er '
            'entitets-uuid-er). Én sannhetskilde per familie; replikaer og cacher er kopier. '
            'Utilgjengelig skilles fra finnes ikke, flyttesignal uten dataverdier, flytting etter '
            'eierens policy (standard: spør først). Ikke implementert i Swift.',
}
EXAMPLE_POLICY = 'default'
EXAMPLE_FAMILY = 'relations'
EXAMPLE_AUTHORITY = 'cell://sky.example/entity/relations'
EXAMPLE_REPLICA = 'cell://eier-mac.example/entity/relations'


def weighted_placement_reference():
    return {
        'type': 'object',
        'title': 'Weighted placement reference',
        'description': 'Weighted i referanseform: weight og reference til cellen som holder '
                       'familien (endepunkt, for eksempel cell://…). Samme vekt som Weighted. '
                       'Ingen innebygd value. Besluttet 18.12.2026, ikke implementert i Swift.',
        'properties': {
            'weight': {'type': 'number'},
            'reference': {'type': 'string', 'minLength': 1,
                          'description': 'Endepunktet til cellen som holder familien.'},
            'value': False,
        },
        'required': ['weight', 'reference'],
        'additionalProperties': True,
        'x-haven': {'status': 'decided-target',
                    'source': 'CellProtocol/Sources/CellBase/PurposeAndInterest/Protocols.swift'},
    }


def storage_placement():
    edge = {'$ref': '#/$defs/' + EDGE}
    return {
        'type': 'object',
        'title': 'Storage placement',
        'description': 'Hvor sannhetskilden, replikaene og cachene for én keypath-familie ligger. '
                       'Nøyaktig én authority. Besluttet 18.12.2026, ikke implementert i Swift.',
        'properties': {
            'family': {'type': 'string', 'minLength': 1,
                       'description': 'Keypath-prefikset; første ledd er labelen GeneralCell konsumerer.'},
            'accessLevel': {'enum': list(ACCESS_LEVELS)},
            'authority': edge,
            'replicas': {'type': 'array', 'items': copy.deepcopy(edge)},
            'caches': {'type': 'array', 'items': {
                'type': 'object',
                'properties': {'reference': {'type': 'string', 'minLength': 1},
                               'ttlSeconds': {'type': 'integer', 'minimum': 1}},
                'required': ['reference', 'ttlSeconds'],
                'additionalProperties': False}},
            'epoch': {'type': 'integer', 'minimum': 0,
                      'description': 'Øker ved hver flytting av sannhetskilden.'},
            'headHash': {'type': 'string', 'description': 'Journalhodet ved siste epoch.'},
            'weightLocked': {'type': 'boolean', 'default': False},
            'movePolicyRef': {'type': 'string', 'description': 'Nøkkel i storageContract.movePolicies.'},
        },
        'required': ['family', 'accessLevel', 'authority', 'epoch'],
        'additionalProperties': False,
    }


def move_signal():
    text = {'type': 'string', 'minLength': 1}
    return {
        'type': 'object',
        'title': 'Placement move signal',
        'description': 'Registreres når sannhetskilden var utilgjengelig og et alternativ med høyere '
                       'vekt oppfylte accessLevel. Ingen dataverdier. Ett signal per vindu.',
        'properties': {
            'family': copy.deepcopy(text), 'from': copy.deepcopy(text), 'to': copy.deepcopy(text),
            'reason': {'enum': list(MOVE_REASONS)},
            'count': {'type': 'integer', 'minimum': 1},
            'windowStart': {'type': 'string', 'format': 'date-time'},
            'windowEnd': {'type': 'string', 'format': 'date-time'},
        },
        'required': ['family', 'from', 'to', 'reason', 'count', 'windowStart', 'windowEnd'],
        'additionalProperties': False,
    }


def move_policy():
    return {
        'type': 'object',
        'title': 'Move policy',
        'description': 'Eierens flyttepolicy. Standard: første signal gir et spørsmål til eieren '
                       'med oppfordring om å velge en policy; ingenting flyttes før det.',
        'properties': {
            'id': {'type': 'string', 'minLength': 1},
            'mode': {'enum': list(POLICY_MODES)},
            'default': {'type': 'boolean'},
        },
        'required': ['id', 'mode'],
        'additionalProperties': False,
    }


def storage_contract():
    return {
        'type': 'object',
        'title': 'Storage contract',
        'description': 'Lagringskontrakten i eierens entitet. Leses fra entiteten alene. '
                       'Besluttet 18.12.2026, ikke implementert i Swift.',
        'properties': {
            'placements': {'type': 'object',
                           'additionalProperties': {'$ref': '#/$defs/' + PLACEMENT}},
            'moveSignals': {'type': 'array', 'items': {'$ref': '#/$defs/' + SIGNAL}},
            'movePolicies': {'type': 'object',
                             'additionalProperties': {'$ref': '#/$defs/' + POLICY}},
        },
        'additionalProperties': False,
        'x-haven': {'status': 'decided-target', 'decisionSource': DECISION_DOCUMENT},
    }


def target_schema(input_schema):
    s = copy.deepcopy(input_schema)
    expect(require(s, 'x-haven', 'decisionsAsOf'), previous.DATE, 'decisionsAsOf')
    deferred = require(s, 'x-haven', 'deferredDecisions')
    expect(require(deferred, DEFERRED_KEY), DEFERRED_TEXT, 'deferredDecisions/' + DEFERRED_KEY)
    del deferred[DEFERRED_KEY]
    add(require(s, 'x-haven'), 'storageContractDecision', copy.deepcopy(DECIDED_NOTE), 'x-haven')
    defs = require(s, '$defs')
    for name, value in ((EDGE, weighted_placement_reference()), (PLACEMENT, storage_placement()),
                        (SIGNAL, move_signal()), (POLICY, move_policy()),
                        (CONTRACT, storage_contract())):
        add(defs, name, value, '$defs')
    add(require(s, 'properties'), ROOT, {'$ref': '#/$defs/' + CONTRACT}, 'properties')
    replace(s, ('x-haven', 'asOf'), DATE)
    replace(s, ('x-haven', 'decisionsAsOf'), DECIDED)
    replace(s, ('title',), 'EntityData – ' + TITLE)
    replace(s, ('$comment',),
            'Bygges av ' + STEP + ' etter 16.09-, 22.09-, 23.09-, undergruppe-, skill-, '
            'entitetsregister-, konferanse-, omtale/agenda- og vektet-referanse-stegene. '
            'Runtime-grunnlaget er urørt.')
    return s


def transform_data(input_data):
    d = copy.deepcopy(input_data)
    add(d, ROOT, {
        'placements': {EXAMPLE_FAMILY: {
            'family': EXAMPLE_FAMILY,
            'accessLevel': 'always-available',
            'authority': {'weight': 1.0, 'reference': EXAMPLE_AUTHORITY},
            'replicas': [{'weight': 0.5, 'reference': EXAMPLE_REPLICA}],
            'epoch': 0,
            'movePolicyRef': EXAMPLE_POLICY,
        }},
        'moveSignals': [],
        'movePolicies': {EXAMPLE_POLICY: {'id': EXAMPLE_POLICY, 'mode': 'ask-first', 'default': True}},
    }, 'example')
    return d


def contract_errors(data):
    """Rules the schema cannot express: placement key is its family, policies resolve, one default."""
    errors = []
    contract = data.get(ROOT)
    if contract is None:
        return errors
    policies = contract.get('movePolicies', {})
    for key, placement in contract.get('placements', {}).items():
        if placement.get('family') != key:
            errors.append(f'storageContract.placements.{key}: family er ikke nøkkelen')
        ref = placement.get('movePolicyRef')
        if ref is not None and ref not in policies:
            errors.append(f'storageContract.placements.{key}: ukjent movePolicyRef {ref}')
    for key, policy in policies.items():
        if policy.get('id') != key:
            errors.append(f'storageContract.movePolicies.{key}: id er ikke nøkkelen')
    if sum(1 for p in policies.values() if p.get('default')) > 1:
        errors.append('storageContract.movePolicies: mer enn én standardpolicy')
    for index, signal in enumerate(contract.get('moveSignals', [])):
        if signal.get('windowEnd', '') < signal.get('windowStart', ''):
            errors.append(f'storageContract.moveSignals[{index}]: vinduet slutter før det starter')
    return errors


def reference_errors(data):
    return previous.reference_errors(data) + contract_errors(data)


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
    replace(graph, ('title',), 'EntityRepresentation – ' + TITLE)
    replace(manifest, ('buildSteps',), require(manifest, 'buildSteps') + [STEP])
    for key, value in {'updatedAt': DATE, 'decisionsAsOf': DECIDED,
                       'latestDecisions': DECISION_DOCUMENT,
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
    print('... -> vektet entitetsreferanse -> lagringskontrakt: bygget og validert. Ingen Swift-endringer.')


if __name__ == '__main__':
    main()
