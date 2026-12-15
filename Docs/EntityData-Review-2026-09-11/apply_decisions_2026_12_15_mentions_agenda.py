"""Append two things after the 21.11 conference step.

Documentation target only. No Swift or runtime behavior changes.

1. The 11.12 mention additions (commit 3460352, implemented in Swift in
   EntityRelationRecordV1): origin kind `chat-mention`, interaction kind
   `mention.observed` and the optional `sourceChronicleRef` on an interaction event.
   They were written by hand into the generated schemas and had no build step, so
   the rebuild in PR #141 dropped them. They are a step now, so a rebuild keeps them.
2. Kjetil's decision 15.12.2026 on the overlap between `agenda` and `agendaChoices`
   in the conference post: the chosen sessions belong to the agenda, so they live in
   `agenda.choices`. The separate `agendaChoices` is removed and rejected.
"""
import copy

import apply_decisions_2026_11_21_conference as previous
from target_validation import check_schema, validate

HERE = previous.HERE
require, expect, add, replace, encoded = (
    previous.require, previous.expect, previous.add, previous.replace, previous.encoded)
STEP = 'apply_decisions_2026_12_15_mentions_agenda.py'
VALIDATOR = 'validate_decisions_2026_12_15_mentions_agenda.py'
DATE = '2026-12-15'
DECISION_DOCUMENT = 'BESLUTNING-AGENDA-OG-OMTALER-2026-12-15.md'
ORIGIN_KIND = 'chat-mention'
INTERACTION_KIND = 'mention.observed'
SOURCE_REF = 'sourceChronicleRef'
SOURCE_REF_SCHEMA = {
    'type': 'string',
    'description': 'Id of the ordinary chronicle entry for the source message (reference, '
                   'not a copy). Added 2026-12-11.'}
SLICE = ('$defs', 'ConferenceParticipantSlice')
LEGACY_NOTE = (
    'Posten beholder de tolv eldre feltene ('
    + ', '.join(sorted(previous.LEGACY_SLICE_FIELDS)) + ') fra 18.11 ved siden av feltene fra '
    '21.11. Overlappet mellom agenda og agendaChoices er løst 15.12.2026: valgte sesjoner '
    'ligger i agenda.choices. Migrering av eksisterende data og celler er ikke avklart; '
    'ConferenceAgendaCell lagrer i dag savedSessionIDs.')
MODEL = (
    'Valgte sesjoner ligger i conference.<entity-uuid>.agenda.choices; agendaChoices finnes '
    'ikke. Besluttet 15.12.2026, ikke implementert i Swift.')


def target_schema(input_schema):
    s = copy.deepcopy(input_schema)
    expect(require(s, 'x-haven', 'decisionsAsOf'), previous.DATE, 'decisionsAsOf')
    defs = require(s, '$defs')

    origin = require(defs, 'EntityRelationOriginKind', 'enum')
    interaction = require(defs, 'EntityRelationInteractionKind', 'enum')
    for values, value, label in ((origin, ORIGIN_KIND, 'origin'), (interaction, INTERACTION_KIND, 'interaction')):
        if value in values:
            raise ValueError(label + ': already applied')
        values.append(value)
    add(require(defs, 'EntityRelationInteractionEvent', 'properties'), SOURCE_REF,
        copy.deepcopy(SOURCE_REF_SCHEMA), 'interaction event')

    props = require(s, *SLICE, 'properties')
    choices = copy.deepcopy(require(props, 'agendaChoices'))
    replace(props, ('agendaChoices',), False)
    agenda = require(props, 'agenda')
    expect(require(agenda, 'type'), 'object', 'agenda/type')
    add(agenda, 'properties', {'choices': choices}, 'agenda')
    replace(agenda, ('description',), require(agenda, 'description') +
            ' 15.12.2026: valgte sesjoner ligger i choices. Andre nøkler er gyldige utvidelser.')

    for key in ('asOf', 'decisionsAsOf'):
        replace(s, ('x-haven', key), DATE)
    replace(s, ('x-haven', 'deferredDecisions', 'conference.legacySliceFields'), LEGACY_NOTE)
    replace(s, ('title',), 'EntityData – løpende målmodell etter beslutningene 15. desember 2026')
    replace(s, ('description',), require(s, 'description') + ' ' + MODEL)
    replace(s, ('$comment',),
            'Bygges av ' + STEP + ' etter 16.09-, 22.09-, 23.09-, undergruppe-, skill-, '
            'entitetsregister- og konferanse-stegene. Runtime-grunnlaget er urørt.')
    return s


def transform_data(input_data):
    d = copy.deepcopy(input_data)
    post = require(d, 'conference', previous.CONFERENCE_UUID)
    chosen = require(post, 'agendaChoices')
    del post['agendaChoices']
    add(post, 'agenda', {'choices': chosen}, 'example/conference')
    return d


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
    replace(graph, ('title',), 'EntityRepresentation – løpende målmodell etter beslutningene 15. desember 2026')
    replace(manifest, ('buildSteps',), require(manifest, 'buildSteps') + [STEP])
    for key, value in {'updatedAt': DATE, 'decisionsAsOf': DATE,
                       'latestDecisions': DECISION_DOCUMENT,
                       'buildCommand': 'python -B ' + STEP,
                       'validationCommand': 'python -B ' + VALIDATOR}.items():
        replace(manifest, (key,), value)
    for schema in (s, graph):
        check_schema(schema)
    validate(s, data)
    errors = previous.previous.reference_errors(data) + previous.conference_reference_errors(data)
    if errors:
        raise ValueError('; '.join(errors))
    artifacts[schema_name], artifacts[graph_name], artifacts[example_name] = s, graph, data
    return artifacts


def main():
    artifacts = build_artifacts()
    for name, value in artifacts.items():
        (HERE / name).write_bytes(encoded(value))
    print('... -> konferanse -> omtaler og agenda: bygget og validert. Ingen Swift-endringer.')


if __name__ == '__main__':
    main()
