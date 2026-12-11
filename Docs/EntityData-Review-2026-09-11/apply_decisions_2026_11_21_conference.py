"""Append the owner's 21.11 conference-entity decision after the 25.09 skills step.

Documentation target only. Source: CellProtocolDocuments Book 37 §7b and
Book/conference_entity_template_v0.json. No Swift or runtime behavior changes.
"""
import copy

import apply_decisions_2026_09_25_skills as previous
from target_validation import check_schema, validate

HERE, DECISION = previous.HERE, previous.DECISION
require, expect, add, replace, encoded = (
    previous.require, previous.expect, previous.add, previous.replace, previous.encoded)
UUID_PATTERN = previous.previous.UUID_PATTERN
STEP = 'apply_decisions_2026_11_21_conference.py'
VALIDATOR = 'validate_decisions_2026_11_21_conference.py'
DATE = '2026-11-21'
CONTRACT = 'CellProtocolDocuments Book/conference_entity_template_v0.json'
CONFERENCE_UUID = '70000000-0000-4000-8000-000000000001'
SESSION_UUID = '70000000-0000-4000-8000-000000000002'
LEGACY_SLICE_FIELDS = {
    'registration', 'profile', 'purposeSnapshot', 'consentRecords', 'visibilityPolicies',
    'publicProfiles', 'defaultPublicProfileId', 'agenda', 'recommendationPreferences',
    'availability', 'scheduling', 'updatedAt'}
TEMPLATE_ROOTS = (
    'event', 'template', 'surfaces', 'project', 'flows', 'messaging', 'assistance',
    'matching', 'incentives')
RESERVED = {
    'surfaces': 'Referanser (cell:///…) til konferansens egne celler og flater. Erstatter '
                'forslaget om cells[] i deltakerens post. Indre form er ikke fastsatt.',
    'project': 'Reservert (fase 3): tasks, milestones, subprojects, meetings, reports.',
    'flows': 'Reservert (fase 4): flows.subscriptions.',
    'messaging': 'Reservert (fase 4): messaging.templates.*.',
    'assistance': 'Reservert (fase 5): assistance.models.',
    'matching': 'Reservert (fase 5): matching.templates.',
    'incentives': 'Reservert (fase 5): formål som belønner samhandling.',
}
DEFERRED = {
    'conference.proofRefForm':
        'Skjemaet ellers bruker bevis-uuid; konferansekontraktens testdata bruker stien '
        'proofs.credentials.<id>. Begge godtas til én form er valgt.',
    'conference.legacySliceFields':
        'Den tidligere unøklede skiva (' + ', '.join(sorted(LEGACY_SLICE_FIELDS)) + ') er '
        'erstattet. Hvor disse feltene eventuelt skal ligge, og migrering av eksisterende '
        'data og celler, er ikke besluttet.',
    'conference.membershipProof':
        'Konferansen utsteder deltakerbevis, og en grant-betingelse kan kreve det. '
        'Betingelsen hører til Agreement-laget og uttrykkes ikke i dette skjemaet. '
        'Bevisets supports-innhold er ikke fastsatt.',
    'conference.matchConsent':
        'matchConsent er et objekt hos deltakeren; innholdet fastsettes i fase 5.',
}
MODEL = (
    'En konferanse er en egen entitet eid av en arrangørgruppe. Deltakerens post '
    'conference.<konferanse-uuid> holder bare deltakerens eget og bare referanser til '
    'EntityRepresentasjoner. Besluttet 21.11.2026, ikke implementert i Swift.')


def uuid_string(description):
    return {'type': 'string', 'pattern': UUID_PATTERN, 'maxLength': 36,
            'description': description}


def participant_slices():
    return {
        'type': 'object', 'title': 'Conference participant slices',
        'description': 'Deltakerens egne poster, én per konferanse, nøklet på '
                       'konferanse-entitetens uuid. ' + MODEL,
        'x-haven': {'status': 'decided-target', 'decidedAt': DATE, 'source': CONTRACT,
                    'runtimeImplemented': False},
        'propertyNames': {'pattern': UUID_PATTERN, 'maxLength': 36},
        'additionalProperties': {'$ref': '#/$defs/ConferenceParticipantSlice'},
    }


def slice_definition():
    return {
        'type': 'object', 'title': 'Conference participant slice',
        'description': 'Bare deltakerens eget for én konferanse. Alle feltene er valgfrie. '
                       'Andre nøkler er gyldige utvidelser. En EntityRepresentation skal ikke '
                       'ligge noe sted under posten.',
        'allOf': [{'$ref': '#/$defs/WithoutEmbeddedRepresentation'}],
        'properties': {
            'role': {'type': 'string', 'description': 'Deltakerens rolle ved konferansen.'},
            'agendaChoices': {'type': 'array', 'items': uuid_string('Sesjons-uuid.'),
                              'description': 'Valgte sesjoner.'},
            'matchConsent': {'type': 'object',
                             'description': 'Hvilke av deltakerens identiteter som kan matches, '
                                            'og for hvilke formål. Innholdet fastsettes i fase 5.'},
            'proofRefs': {
                'type': 'array',
                'items': {'type': 'string', 'anyOf': [
                    {'pattern': UUID_PATTERN, 'maxLength': 36},
                    {'pattern': '^proofs[.]credentials[.].+'}]},
                'description': 'Referanser til proofs.credentials: bevis-uuid, eller stien '
                               'proofs.credentials.<id> slik kontraktens testdata bruker.'},
            'entityRepresentationRefs': {
                'type': 'array',
                'items': {'type': 'string', 'anyOf': [
                    {'pattern': UUID_PATTERN, 'maxLength': 36},
                    {'pattern': '^cell:///.+'}]},
                'description': 'Referanser (uuid eller cell:///…) til EntityRepresentasjoner '
                               'som ligger utenfor posten.'},
        },
    }


def no_embedding_definition():
    recurse = {'$ref': '#/$defs/WithoutEmbeddedRepresentation'}
    return {
        'description': 'Rekursiv sperre: ingen nøkkel entityRepresentation eller '
                       'entityRepresentations, og intet objekt med type EntityRepresentation.',
        'propertyNames': {'not': {'enum': ['entityRepresentation', 'entityRepresentations']}},
        'not': {'type': 'object', 'required': ['type'],
                'properties': {'type': {'const': 'EntityRepresentation'}}},
        'additionalProperties': recurse,
        'items': recurse,
    }


def event_root():
    return {
        'type': 'object', 'title': 'Event root',
        'description': 'Arrangementet, i konferanse-entitetens egne data. Nøkler utenfor '
                       'malen er gyldige utvidelser. Arrangørens liste over arrangementer '
                       'bygges ved dekoding fra ownedBy og lagres ikke.',
        'required': ['ownedBy'],
        'properties': {
            'ownedBy': uuid_string('Arrangørens entitets-uuid.'),
            'partOf': uuid_string('Overordnet arrangement eller serie. Sykler må avvises av dekoderen.'),
            'name': {'type': 'string'},
            'startsAt': {'type': 'string', 'format': 'date-time'},
            'endsAt': {'type': 'string', 'format': 'date-time'},
            'venue': {'type': 'string'},
        },
    }


def template_root():
    return {
        'type': 'object', 'title': 'Template root',
        'description': 'Malen arrangementet bygger på. At versjonen finnes, kontrolleres separat.',
        'required': ['ref', 'version'],
        'properties': {'ref': uuid_string('Malens uuid.'),
                       'version': {'type': 'string', 'minLength': 1}},
    }


def target_schema(input_schema):
    s = copy.deepcopy(input_schema)
    expect(require(s, 'x-haven', 'decisionsAsOf'), '2026-09-25', 'decisionsAsOf')
    expect(set(require(s, 'properties', 'conference', 'properties')),
           LEGACY_SLICE_FIELDS, 'conference/properties')
    replace(s, ('properties', 'conference'), participant_slices())
    add(require(s, '$defs'), 'ConferenceParticipantSlice', slice_definition(), '$defs')
    add(require(s, '$defs'), 'WithoutEmbeddedRepresentation', no_embedding_definition(), '$defs')

    group = ('properties', 'groups', 'additionalProperties')
    expect(set(require(s, *group, 'properties')), {'name', 'members', 'partOf'}, 'group/properties')
    add(require(s, *group, 'properties'), 'admins', {
        'type': 'array', 'uniqueItems': True,
        'items': uuid_string('Entitets-uuid; må også stå i members.'),
        'description': 'Valgfrie administratorer, brukt av en arrangørgruppe. At hver '
                       'administrator er medlem, kontrolleres separat.'}, 'group/properties')

    props = require(s, 'properties')
    add(props, 'event', event_root(), 'properties')
    add(props, 'template', template_root(), 'properties')
    for name, description in RESERVED.items():
        add(props, name, {'type': 'object', 'description': description}, 'properties')
    add(s, 'dependentRequired', {'event': ['template']}, 'schema')

    for key in ('asOf', 'decisionsAsOf'):
        replace(s, ('x-haven', key), DATE)
    add(require(s, 'x-haven'), 'conferenceDecisionSource', CONTRACT, 'x-haven')
    for key, value in DEFERRED.items():
        add(require(s, 'x-haven', 'deferredDecisions'), key, value, 'x-haven/deferredDecisions')
    replace(s, ('title',), 'EntityData – løpende målmodell etter beslutningene 21. november 2026')
    replace(s, ('description',), require(s, 'description') + ' ' + MODEL)
    replace(s, ('$comment',),
            'Bygges av ' + STEP + ' etter 16.09-, 22.09-, 23.09-, undergruppe- og '
            'skill-stegene. Runtime-grunnlaget er urørt.')
    return s


def transform_data(input_data):
    d = copy.deepcopy(input_data)
    node = require(d, 'entityRepresentation', 'nodeIdentifier')
    add(d, 'conference', {CONFERENCE_UUID: {
        'role': 'participant',
        'agendaChoices': [SESSION_UUID],
        'matchConsent': {},
        'proofRefs': [],
        'entityRepresentationRefs': [node],
    }}, 'example')
    return d


def conference_reference_errors(data):
    """Checks JSON Schema cannot express, for complete local example maps only."""
    errors = []
    credentials = data.get('proofs', {}).get('credentials', {})
    for key, post in data.get('conference', {}).items():
        for ref in post.get('proofRefs', []):
            if ref.removeprefix('proofs.credentials.') not in credentials:
                errors.append(f'conference/{key}/proofRefs: unknown proof UUID: {ref}')
    for key, group in data.get('groups', {}).items():
        for admin in group.get('admins', []):
            if admin not in group['members']:
                errors.append(f'groups/{key}/admins: not a member: {admin}')
    return errors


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
    replace(graph, ('title',), 'EntityRepresentation – løpende målmodell etter beslutningene 21. november 2026')
    replace(manifest, ('buildSteps',), require(manifest, 'buildSteps') + [STEP])
    for key, value in {'updatedAt': DATE, 'decisionsAsOf': DATE,
                       'buildCommand': 'python -B ' + STEP,
                       'validationCommand': 'python -B ' + VALIDATOR}.items():
        replace(manifest, (key,), value)
    # The 22.09 step rebuilds the manifest, so the pointer is restored here.
    add(manifest, 'proposals', 'proposals-2026-09-24.json', 'manifest')
    for schema in (s, graph):
        check_schema(schema)
    validate(s, data)
    errors = previous.previous.group_reference_errors(data) + conference_reference_errors(data)
    if errors:
        raise ValueError('; '.join(errors))
    artifacts[schema_name], artifacts[graph_name], artifacts[example_name] = s, graph, data
    return artifacts


def main():
    artifacts = build_artifacts()
    for name, value in artifacts.items():
        (HERE / name).write_bytes(encoded(value))
    print('... -> skills -> konferanse som entitet: bygget og validert. Ingen Swift-endringer.')


if __name__ == '__main__':
    main()
