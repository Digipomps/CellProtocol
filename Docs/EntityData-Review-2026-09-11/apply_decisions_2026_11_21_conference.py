"""Append the owner's 21.11 conference-entity decision after the 18.11 entity register.

Documentation target only. Source: CellProtocolDocuments Book 37 §7b and
Book/conference_entity_template_v0.json. No Swift or runtime behavior changes.

Builds on the entity register: the conference is an entity in `entities` with
kind = event, the organizer is an entity with kind = group, and the participant's
post is `conference.<entity-uuid>`.
"""
import copy

import apply_decisions_2026_11_18_entity_register as previous
from target_validation import check_schema, validate

HERE, DECISION = previous.HERE, previous.DECISION
require, expect, add, replace, encoded = (
    previous.require, previous.expect, previous.add, previous.replace, previous.encoded)
UUID_PATTERN = previous.UUID_PATTERN
STEP = 'apply_decisions_2026_11_21_conference.py'
VALIDATOR = 'validate_decisions_2026_11_21_conference.py'
DATE = '2026-11-21'
CONTRACT = 'CellProtocolDocuments Book/conference_entity_template_v0.json'
CONFERENCE_UUID = previous.CONFERENCE_ENTITY
SESSION_UUID = '70000000-0000-4000-8000-000000000003'
LEGACY_SLICE_FIELDS = {
    'registration', 'profile', 'purposeSnapshot', 'consentRecords', 'visibilityPolicies',
    'publicProfiles', 'defaultPublicProfileId', 'agenda', 'recommendationPreferences',
    'availability', 'scheduling', 'updatedAt'}
NEW_SLICE_FIELDS = {'role', 'agendaChoices', 'matchConsent', 'proofRefs', 'entityRepresentationRefs'}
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
DECIDED = {
    'conference.cells': 'Besluttet 21.11.2026: cells[] flyttes til konferansens egen surfaces. '
                        'Deltakerposten har ikke cells[].',
    'conference.matchConsent': 'Besluttet 21.11.2026: ja, hos deltakeren. Innholdet i objektet '
                               'fastsettes i fase 5.',
    'agreements.membershipProofCondition':
        'Besluttet 21.11.2026: ja, og konferansen utsteder deltakerbeviset. Betingelsen hører '
        'til Agreement-laget og uttrykkes ikke i dette skjemaet. Bevisets supports-innhold er '
        'ikke fastsatt.',
}
DEFERRED = {
    'conference.legacySliceFields':
        'Posten beholder de tolv eldre feltene (' + ', '.join(sorted(LEGACY_SLICE_FIELDS)) + ') '
        'fra 18.11 ved siden av de fem fra 21.11. Overlapp (agenda og agendaChoices) og '
        'migrering av eksisterende data og celler er ikke avklart.',
    'conference.proofRefForm':
        'Skjemaet ellers bruker bevis-uuid; konferansekontraktens testdata bruker stien '
        'proofs.credentials.<id>. Begge godtas til én form er valgt.',
}
MODEL = (
    'En konferanse er en egen entitet (kind = event i entities) eid av en arrangørgruppe. '
    'Deltakerens post conference.<entity-uuid> holder bare deltakerens eget og bare '
    'referanser til EntityRepresentasjoner. Besluttet 21.11.2026, ikke implementert i Swift.')


def uuid_string(description):
    return {'type': 'string', 'pattern': UUID_PATTERN, 'maxLength': 36,
            'description': description}


def slice_definition(old_slice):
    """The 18.11 slice with its twelve fields kept, plus the five from 21.11."""
    slice_schema = copy.deepcopy(old_slice)
    expect(set(require(slice_schema, 'properties')), LEGACY_SLICE_FIELDS, 'conference/slice/properties')
    add(slice_schema, 'allOf', [{'$ref': '#/$defs/WithoutEmbeddedRepresentation'}], 'conference/slice')
    replace(slice_schema, ('description',),
            require(slice_schema, 'description') + ' 21.11: bare deltakerens eget og bare '
            'referanser til EntityRepresentasjoner. Alle feltene er valgfrie; andre nøkler er '
            'gyldige utvidelser. En EntityRepresentation skal ikke ligge noe sted under posten.')
    props = require(slice_schema, 'properties')
    add(props, 'role', {'type': 'string', 'description': 'Deltakerens rolle ved konferansen.'}, 'slice')
    add(props, 'agendaChoices', {'type': 'array', 'items': uuid_string('Sesjons-uuid.'),
                                 'description': 'Valgte sesjoner.'}, 'slice')
    add(props, 'matchConsent', {
        'type': 'object',
        'description': 'Hvilke av deltakerens identiteter som kan matches, og for hvilke formål. '
                       'Innholdet fastsettes i fase 5.'}, 'slice')
    add(props, 'proofRefs', {
        'type': 'array',
        'items': {'type': 'string', 'anyOf': [
            {'pattern': UUID_PATTERN, 'maxLength': 36},
            {'pattern': '^proofs[.]credentials[.].+'}]},
        'description': 'Referanser til proofs.credentials: bevis-uuid, eller stien '
                       'proofs.credentials.<id> slik kontraktens testdata bruker.'}, 'slice')
    add(props, 'entityRepresentationRefs', {
        'type': 'array',
        'items': {'type': 'string', 'anyOf': [
            {'pattern': UUID_PATTERN, 'maxLength': 36},
            {'pattern': '^cell:///.+'}]},
        'description': 'Referanser til EntityRepresentasjoner som ligger utenfor posten: '
                       'entitets-uuid i entities, eller cell:///…'}, 'slice')
    return slice_schema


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
    expect(require(s, 'x-haven', 'decisionsAsOf'), '2026-11-18', 'decisionsAsOf')
    conference = ('properties', 'conference')
    old_slice = require(s, *conference, 'additionalProperties')
    add(require(s, '$defs'), 'ConferenceParticipantSlice', slice_definition(old_slice), '$defs')
    add(require(s, '$defs'), 'WithoutEmbeddedRepresentation', no_embedding_definition(), '$defs')
    replace(s, conference + ('additionalProperties',), {'$ref': '#/$defs/ConferenceParticipantSlice'})
    replace(s, conference + ('description',), require(s, *conference, 'description') + ' ' + MODEL)
    replace(s, conference + ('x-haven',), {
        **require(s, *conference, 'x-haven'), 'decidedAt': DATE, 'source': CONTRACT})

    group = ('properties', 'groups', 'additionalProperties')
    expect(set(require(s, *group, 'properties')), {'members', 'partOf'}, 'group/properties')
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
    deferred = require(s, 'x-haven', 'deferredDecisions')
    for key, value in DECIDED.items():
        replace(deferred, (key,), value)
    for key, value in DEFERRED.items():
        add(deferred, key, value, 'x-haven/deferredDecisions')
    replace(s, ('title',), 'EntityData – løpende målmodell etter beslutningene 21. november 2026')
    replace(s, ('description',), require(s, 'description') + ' ' + MODEL)
    replace(s, ('$comment',),
            'Bygges av ' + STEP + ' etter 16.09-, 22.09-, 23.09-, undergruppe-, skill- og '
            'entitetsregister-stegene. Runtime-grunnlaget er urørt.')
    return s


def transform_data(input_data):
    d = copy.deepcopy(input_data)
    expect(require(d, 'conference'), {CONFERENCE_UUID: {}}, 'example/conference')
    reference = next(key for key, value in require(d, 'entities').items()
                     if value['kind'] == 'person' and key != previous.ENTITY_A)
    replace(d, ('conference', CONFERENCE_UUID), {
        'role': 'participant',
        'agendaChoices': [SESSION_UUID],
        'matchConsent': {},
        'proofRefs': [],
        'entityRepresentationRefs': [reference],
    })
    return d


def conference_reference_errors(data):
    """Checks JSON Schema cannot express, for complete local example maps only."""
    errors = []
    credentials = {key.lower() for key in data.get('proofs', {}).get('credentials', {})}
    entities = {key.lower() for key in data.get('entities', {})}
    for key, post in data.get('conference', {}).items():
        for ref in post.get('proofRefs', []):
            if ref.removeprefix('proofs.credentials.').lower() not in credentials:
                errors.append(f'conference/{key}/proofRefs: unknown proof UUID: {ref}')
        for ref in post.get('entityRepresentationRefs', []):
            if not ref.startswith('cell:///') and ref.lower() not in entities:
                errors.append(f'conference/{key}/entityRepresentationRefs: unknown entity UUID: {ref}')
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
    errors = previous.reference_errors(data) + conference_reference_errors(data)
    if errors:
        raise ValueError('; '.join(errors))
    artifacts[schema_name], artifacts[graph_name], artifacts[example_name] = s, graph, data
    return artifacts


def main():
    artifacts = build_artifacts()
    for name, value in artifacts.items():
        (HERE / name).write_bytes(encoded(value))
    print('... -> entitetsregister -> konferanse som entitet: bygget og validert. Ingen Swift-endringer.')


if __name__ == '__main__':
    main()
