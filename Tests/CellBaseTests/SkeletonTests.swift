// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

final class SkeletonTests: XCTestCase {
    private func decodeJSONObject(_ data: Data, file: StaticString = #file, line: UInt = #line) -> [String: Any] {
        do {
            let obj = try JSONSerialization.jsonObject(with: data, options: [])
            guard let dict = obj as? [String: Any] else {
                XCTFail("Expected top-level JSON object", file: file, line: line)
                return [:]
            }
            return dict
        } catch {
            XCTFail("JSON decode failed: \(error)", file: file, line: line)
            return [:]
        }
    }

    private func mapList(_ values: [ValueType]) -> ValueType {
        .list(values)
    }

    private func mapObject(_ values: [String: ValueType]) -> ValueType {
        .object(values)
    }

    private func mapFloat(_ value: Double) -> ValueType {
        .float(value)
    }

    func testTextEncodesWithWrapperKey() throws {
        let element = SkeletonElement.Text(SkeletonText(text: "Hello"))
        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        XCTAssertNotNil(json["Text"], "Expected wrapper key 'Text' to be present")
    }

    func testTextAreaEncodesWithWrapperKey() throws {
        let element = SkeletonElement.TextArea(SkeletonTextArea(
            text: "Hello",
            sourceKeypath: "chat.editorDraft",
            targetKeypath: "chat.postMessage",
            placeholder: "Skriv melding",
            minLines: 4,
            maxLines: 10,
            submitOnEnter: true,
            submitActionKeypath: "chat.submitMessage",
            editorMode: .richMarkdown
        ))
        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        XCTAssertNotNil(json["TextArea"], "Expected wrapper key 'TextArea' to be present")
        let textarea = json["TextArea"] as? [String: Any]
        XCTAssertEqual(textarea?["editorMode"] as? String, "richMarkdown")
        XCTAssertEqual(textarea?["submitActionKeypath"] as? String, "chat.submitMessage")
    }

    func testTextAreaDecodesWrapped() throws {
        let json = """
        {
          "TextArea": {
            "text": "Hei",
            "sourceKeypath": "chat.editorDraft",
            "targetKeypath": "chat.postMessage",
            "placeholder": "Skriv melding",
            "minLines": 3,
            "maxLines": 9,
            "submitOnEnter": true,
            "submitActionKeypath": "chat.submitMessage",
            "editorMode": "richMarkdown"
          }
        }
        """
        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .TextArea(textArea) = element else {
            XCTFail("Expected TextArea element")
            return
        }
        XCTAssertEqual(textArea.sourceKeypath, "chat.editorDraft")
        XCTAssertEqual(textArea.targetKeypath, "chat.postMessage")
        XCTAssertEqual(textArea.minLines, 3)
        XCTAssertEqual(textArea.maxLines, 9)
        XCTAssertEqual(textArea.submitOnEnter, true)
        XCTAssertEqual(textArea.submitActionKeypath, "chat.submitMessage")
        XCTAssertEqual(textArea.editorMode, .richMarkdown)
    }

    func testTextFieldAutocompleteEncodesAndDecodes() throws {
        let element = SkeletonElement.TextField(SkeletonTextField(
            sourceKeypath: "agreement.state.selectedGrant.keypath",
            targetKeypath: "agreement.setSelectedGrantKeypath",
            placeholder: "person.displayName",
            autocomplete: SkeletonAutocomplete(
                queryActionKeypath: "agreement.keypathSetQuery",
                suggestionsKeypath: "agreement.state.keypathNormalization.suggestions",
                optionLabelKeypath: "label",
                optionValueKeypath: "canonical",
                optionDetailKeypaths: ["canonical", "category", "status"],
                selectionActionKeypath: "agreement.keypathSelectSuggestion",
                debounceMilliseconds: 125,
                minCharacters: 2,
                allowsCustomValue: false
            )
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let fieldJSON = json["TextField"] as? [String: Any]
        let autocompleteJSON = fieldJSON?["autocomplete"] as? [String: Any]
        XCTAssertEqual(autocompleteJSON?["queryActionKeypath"] as? String, "agreement.keypathSetQuery")
        XCTAssertEqual(autocompleteJSON?["suggestionsKeypath"] as? String, "agreement.state.keypathNormalization.suggestions")
        XCTAssertEqual(autocompleteJSON?["optionValueKeypath"] as? String, "canonical")
        XCTAssertEqual(autocompleteJSON?["debounceMilliseconds"] as? Int, 125)
        XCTAssertEqual(autocompleteJSON?["minCharacters"] as? Int, 2)
        XCTAssertEqual(autocompleteJSON?["allowsCustomValue"] as? Bool, false)

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .TextField(textField) = decoded else {
            XCTFail("Expected TextField element")
            return
        }
        XCTAssertEqual(textField.autocomplete?.queryActionKeypath, "agreement.keypathSetQuery")
        XCTAssertEqual(textField.autocomplete?.optionDetailKeypaths, ["canonical", "category", "status"])
        XCTAssertEqual(textField.autocomplete?.allowsCustomValue, false)
    }

    func testButtonIconEncodesAndDecodes() throws {
        let element = SkeletonElement.Button(SkeletonButton(
            keypath: "arendalsukaParticipant.participant.setActiveTab",
            label: "Program",
            payload: .string("program"),
            icon: "calendar"
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let buttonJSON = json["Button"] as? [String: Any]
        XCTAssertEqual(buttonJSON?["icon"] as? String, "calendar")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Button(button) = decoded else {
            XCTFail("Expected Button element")
            return
        }
        XCTAssertEqual(button.icon, "calendar")
    }

    func testButtonWithoutIconOmitsIconKeyAndDecodesNil() throws {
        let element = SkeletonElement.Button(SkeletonButton(
            keypath: "arendalsukaParticipant.participant.refreshFromAtlas",
            label: "Oppdater program"
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let buttonJSON = json["Button"] as? [String: Any]
        XCTAssertNil(buttonJSON?["icon"], "icon key should be omitted when nil, matching SkeletonImage.name's encodeIfPresent convention")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Button(button) = decoded else {
            XCTFail("Expected Button element")
            return
        }
        XCTAssertNil(button.icon)
    }

    func testButtonDecodesLegacyJSONWithoutIconField() throws {
        let json = """
        {
          "Button": {
            "keypath": "arendalsukaParticipant.participant.refreshFromAtlas",
            "label": "Oppdater program"
          }
        }
        """
        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Button(button) = element else {
            XCTFail("Expected Button element")
            return
        }
        XCTAssertEqual(button.label, "Oppdater program")
        XCTAssertNil(button.icon)
    }

    func testFileUploadEncodesWithWrapperKey() throws {
        let element = SkeletonElement.FileUpload(SkeletonFileUpload(
            title: "Upload image",
            helperText: "Velg bilde som sendes til cellen.",
            valueKeypath: "profile.attachment",
            stateKeypath: "profile.attachmentState",
            actionKeypath: "profile.uploadAttachment",
            acceptedContentTypes: ["image/*", "application/pdf"],
            allowsMultiple: true,
            supportsDrop: true,
            maxSizeBytes: 5_242_880,
            uploadMode: "base64"
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let uploadJSON = json["FileUpload"] as? [String: Any]
        XCTAssertEqual(uploadJSON?["title"] as? String, "Upload image")
        XCTAssertEqual(uploadJSON?["valueKeypath"] as? String, "profile.attachment")
        XCTAssertEqual(uploadJSON?["stateKeypath"] as? String, "profile.attachmentState")
        XCTAssertEqual(uploadJSON?["actionKeypath"] as? String, "profile.uploadAttachment")
        XCTAssertEqual(uploadJSON?["allowsMultiple"] as? Bool, true)
        XCTAssertEqual(uploadJSON?["supportsDrop"] as? Bool, true)
        XCTAssertEqual(uploadJSON?["maxSizeBytes"] as? Int, 5_242_880)
        XCTAssertEqual(uploadJSON?["uploadMode"] as? String, "base64")
    }

    func testFileUploadDecodesPlannedAliasFields() throws {
        let json = """
        {
          "FileUpload": {
            "label": "Attach proof",
            "sourceKeypath": "proof.current",
            "stateKeypath": "proof.transfer",
            "targetKeypath": "proof.upload",
            "accept": ["public.image"],
            "multiple": true,
            "supportsDrop": true,
            "uploadMode": "chunked"
          }
        }
        """

        let element = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case let .FileUpload(fileUpload) = element else {
            return XCTFail("Expected FileUpload element")
        }

        XCTAssertEqual(fileUpload.title, "Attach proof")
        XCTAssertEqual(fileUpload.valueKeypath, "proof.current")
        XCTAssertEqual(fileUpload.stateKeypath, "proof.transfer")
        XCTAssertEqual(fileUpload.actionKeypath, "proof.upload")
        XCTAssertEqual(fileUpload.acceptedContentTypes, ["public.image"])
        XCTAssertEqual(fileUpload.allowsMultiple, true)
        XCTAssertEqual(fileUpload.supportsDrop, true)
        XCTAssertEqual(fileUpload.uploadMode, "chunked")
    }

    func testTabsEncodeDecodeWrapped() throws {
        let element = SkeletonElement.Tabs(SkeletonTabs(
            tabsKeypath: "agreement.state.tabs",
            activeTabStateKeypath: "agreement.state.activeTabID",
            selectionActionKeypath: "agreement.selectTab",
            panels: [
                SkeletonTabPanel(id: "overview", content: [.Text(SkeletonText(text: "Overview"))]),
                SkeletonTabPanel(id: "grants", content: [.Text(SkeletonText(text: "Grants"))])
            ]
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let tabsJSON = json["Tabs"] as? [String: Any]
        XCTAssertEqual(tabsJSON?["tabsKeypath"] as? String, "agreement.state.tabs")
        XCTAssertEqual(tabsJSON?["activeTabStateKeypath"] as? String, "agreement.state.activeTabID")
        XCTAssertEqual(tabsJSON?["selectionActionKeypath"] as? String, "agreement.selectTab")
        XCTAssertEqual(tabsJSON?["idKeypath"] as? String, "id")
        XCTAssertEqual(tabsJSON?["labelKeypath"] as? String, "title")
        XCTAssertEqual((tabsJSON?["panels"] as? [[String: Any]])?.count, 2)

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Tabs(tabs) = decoded else {
            XCTFail("Expected Tabs element")
            return
        }
        XCTAssertEqual(tabs.tabsKeypath, "agreement.state.tabs")
        XCTAssertEqual(tabs.activeTabStateKeypath, "agreement.state.activeTabID")
        XCTAssertEqual(tabs.panels.map(\.id), ["overview", "grants"])
    }

    func testVisualizationEncodeDecodeWrapped() throws {
        let element = SkeletonElement.Visualization(
            SkeletonVisualization(
                kind: "network",
                keypath: "graph.state.snapshot",
                stateKeypath: "graph.state.selection",
                actionKeypath: "graph.selectNode",
                spec: .object([
                    "nodes": .list([
                        .object([
                            "id": .string("a"),
                            "label": .string("Alpha")
                        ])
                    ]),
                    "edges": .list([
                        .object([
                            "source": .string("a"),
                            "target": .string("a")
                        ])
                    ])
                ])
            )
        )

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let visualizationJSON = json["Visualization"] as? [String: Any]
        XCTAssertEqual(visualizationJSON?["kind"] as? String, "network")
        XCTAssertEqual(visualizationJSON?["keypath"] as? String, "graph.state.snapshot")
        XCTAssertEqual(visualizationJSON?["stateKeypath"] as? String, "graph.state.selection")
        XCTAssertEqual(visualizationJSON?["actionKeypath"] as? String, "graph.selectNode")
        XCTAssertNotNil(visualizationJSON?["spec"] as? [String: Any])

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Visualization(visualization) = decoded else {
            return XCTFail("Expected Visualization element")
        }

        XCTAssertEqual(visualization.kind, "network")
        XCTAssertEqual(visualization.keypath, "graph.state.snapshot")
        XCTAssertEqual(visualization.stateKeypath, "graph.state.selection")
        XCTAssertEqual(visualization.actionKeypath, "graph.selectNode")
        XCTAssertEqual(try? visualization.spec?.jsonString(), try? element.specificationJSON())
    }

    func testMapVisualizationEncodeDecodeWrapped() throws {
        let spec = MapVisualizationSpec(
            coordinateSpace: .planar,
            base: .image(
                MapVisualizationImageBase(
                    url: "https://example.com/floor.png",
                    bounds: MapVisualizationBounds(minX: 0, minY: 0, maxX: 1000, maxY: 800),
                    intrinsicSize: MapVisualizationSize(width: 2000, height: 1600)
                )
            ),
            viewport: MapVisualizationViewport(
                center: MapVisualizationCoordinate(500, 400),
                zoom: 1.5
            ),
            fit: .fitBase,
            features: [
                MapVisualizationFeature(
                    id: "booth-a",
                    geometry: .point(MapVisualizationCoordinate(120, 240)),
                    label: "Booth A",
                    properties: [
                        "category": .string("booth")
                    ],
                    selectable: true,
                    style: MapVisualizationStyle(
                        fillColor: "#2563EB",
                        radius: 10
                    )
                ),
                MapVisualizationFeature(
                    id: "zone-1",
                    geometry: .polygon([
                        MapVisualizationCoordinate(300, 120),
                        MapVisualizationCoordinate(640, 120),
                        MapVisualizationCoordinate(640, 360),
                        MapVisualizationCoordinate(300, 360)
                    ]),
                    label: "Zone 1",
                    selectable: true,
                    style: MapVisualizationStyle(
                        strokeColor: "#0F172A",
                        strokeWidth: 2,
                        fillColor: "#38BDF8",
                        fillOpacity: 0.24
                    )
                )
            ],
            revision: "map-v1"
        )

        let element = SkeletonElement.Visualization(
            SkeletonVisualization(
                kind: "map",
                keypath: "venue.map",
                stateKeypath: "venue.mapSelection",
                actionKeypath: "venue.selectMapFeature",
                spec: spec.valueType
            )
        )

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let visualizationJSON = json["Visualization"] as? [String: Any]
        XCTAssertEqual(visualizationJSON?["kind"] as? String, "map")
        XCTAssertEqual(visualizationJSON?["keypath"] as? String, "venue.map")
        XCTAssertEqual(visualizationJSON?["stateKeypath"] as? String, "venue.mapSelection")
        XCTAssertEqual(visualizationJSON?["actionKeypath"] as? String, "venue.selectMapFeature")

        let specJSON = visualizationJSON?["spec"] as? [String: Any]
        XCTAssertEqual(specJSON?["coordinateSpace"] as? String, "planar")
        XCTAssertEqual(specJSON?["revision"] as? String, "map-v1")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Visualization(visualization) = decoded else {
            return XCTFail("Expected Visualization element")
        }

        XCTAssertEqual(visualization.kind, "map")
        XCTAssertEqual(visualization.keypath, "venue.map")
        XCTAssertEqual(visualization.stateKeypath, "venue.mapSelection")
        XCTAssertEqual(visualization.actionKeypath, "venue.selectMapFeature")

        let decodedSpec = try XCTUnwrap(MapVisualizationSpec.decode(from: visualization.spec))
        XCTAssertEqual(decodedSpec.coordinateSpace, .planar)
        XCTAssertEqual(decodedSpec.revision, "map-v1")
        XCTAssertEqual(decodedSpec.features.count, 2)
        XCTAssertEqual(decodedSpec.features.first?.id, "booth-a")
    }

    func testSpatialFeaturePayloadRoundTripsInsideMapFeatureProperties() throws {
        let payload = SpatialFeaturePayload(
            featureId: "artifact-oslo-1",
            kind: "artifact",
            positionDisclosure: "coarse",
            accuracyMeters: 250,
            purposeRefs: ["personal.chat.assist.spatial-query"],
            interestRefs: ["coffee", "neighbor-help"],
            matchExplanation: SpatialMatchExplanation(
                summary: "Matched coffee interest and nearby help purpose.",
                matchedPurposeRefs: ["personal.chat.assist.spatial-query"],
                matchedInterestRefs: ["coffee"],
                score: 13
            ),
            contactEndpoint: SpatialContactEndpointReference(
                endpointId: "contact-anna",
                displayName: "Anna",
                cellEndpoint: "cell:///ContactEndpoint",
                capabilityRef: "capability:contact:anna"
            ),
            mediaRefs: [
                SpatialMediaReference(id: "text-1", kind: "text", title: "Note"),
                SpatialMediaReference(id: "audio-1", kind: "audio", mimeType: "audio/mpeg", cellEndpoint: "cell:///Media/audio-1"),
                SpatialMediaReference(id: "image-1", kind: "image", mimeType: "image/jpeg", cellEndpoint: "cell:///Media/image-1", previewKeypath: "preview"),
                SpatialMediaReference(id: "anchor-1", kind: "ar", title: "AR fallback marker")
            ],
            visibility: "nearby",
            expiresAt: "2026-05-29T12:00:00Z",
            sourceCellEndpoint: "cell:///SpatialArtifact",
            proofRefs: ["proof:publisher-consent"]
        )

        let properties = try XCTUnwrap(payload.mapFeatureProperties)
        XCTAssertEqual(properties["schema"], .string("haven.spatial.feature.v1"))
        XCTAssertEqual(properties["featureId"], .string("artifact-oslo-1"))
        XCTAssertEqual(properties["positionDisclosure"], .string("coarse"))

        guard case .list(let mediaRefs)? = properties["mediaRefs"] else {
            return XCTFail("Expected mediaRefs list")
        }
        XCTAssertEqual(mediaRefs.count, 4)
        let mediaKinds = Set(mediaRefs.compactMap { value -> String? in
            guard case .object(let object) = value,
                  case .string(let kind)? = object["kind"] else {
                return nil
            }
            return kind
        })
        XCTAssertEqual(mediaKinds, Set(["text", "audio", "image", "ar"]))

        let spec = MapVisualizationSpec(
            coordinateSpace: .geospatial,
            viewport: MapVisualizationViewport(
                center: MapVisualizationCoordinate(10.7522, 59.9139),
                zoom: 14
            ),
            fit: .fitFeatures,
            features: [
                MapVisualizationFeature(
                    id: payload.featureId,
                    geometry: .point(MapVisualizationCoordinate(10.7522, 59.9139)),
                    label: "Coffee note",
                    properties: properties,
                    selectable: true,
                    style: MapVisualizationStyle(fillColor: "#0EA5E9", radius: 9)
                )
            ],
            revision: "spatial-v1"
        )

        let reparsedSpec = try XCTUnwrap(MapVisualizationSpec.decode(from: spec.valueType))
        let reparsedPayload = try XCTUnwrap(
            SpatialFeaturePayload.decode(fromProperties: reparsedSpec.features.first?.properties)
        )
        XCTAssertEqual(reparsedPayload, payload)
        XCTAssertEqual(reparsedPayload.contactEndpoint?.cellEndpoint, "cell:///ContactEndpoint")
        XCTAssertEqual(reparsedPayload.mediaRefs.last?.kind, "ar")
    }

    func testMapVisualizationSpecDecodesGeospatialValueType() throws {
        let tileBase = mapObject([
            "kind": .string("tiles"),
            "urlTemplate": .string("https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png"),
            "attribution": .string("OpenStreetMap"),
            "minZoom": mapFloat(2),
            "maxZoom": mapFloat(18),
            "subdomains": mapList([.string("a"), .string("b"), .string("c")])
        ])
        let viewport = mapObject([
            "center": mapList([mapFloat(10.7522), mapFloat(59.9139)]),
            "zoom": mapFloat(5)
        ])
        let pointFeature = mapObject([
            "id": .string("oslo"),
            "geometry": mapObject([
                "type": .string("point"),
                "coordinates": mapList([mapFloat(10.7522), mapFloat(59.9139)])
            ]),
            "label": .string("Oslo"),
            "selectable": .bool(true),
            "style": mapObject([
                "fillColor": .string("#2563EB"),
                "radius": mapFloat(8)
            ])
        ])
        let routeFeature = mapObject([
            "id": .string("route-1"),
            "geometry": mapObject([
                "type": .string("polyline"),
                "coordinates": mapList([
                    mapList([mapFloat(10.70), mapFloat(59.91)]),
                    mapList([mapFloat(10.80), mapFloat(59.95)])
                ])
            ])
        ])
        let raw = mapObject([
            "coordinateSpace": .string("geospatial"),
            "base": tileBase,
            "viewport": viewport,
            "fit": .string("manual"),
            "features": mapList([pointFeature, routeFeature]),
            "revision": .string("geo-rev-1")
        ])

        let spec = try XCTUnwrap(MapVisualizationSpec.decode(from: raw))
        XCTAssertEqual(spec.coordinateSpace, .geospatial)
        XCTAssertEqual(spec.fit, .manual)
        XCTAssertEqual(spec.revision, "geo-rev-1")

        guard case let .tiles(base)? = spec.base else {
            return XCTFail("Expected tile base")
        }
        XCTAssertEqual(base.urlTemplate, "https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png")
        XCTAssertEqual(base.subdomains ?? [], ["a", "b", "c"])

        XCTAssertEqual(spec.viewport?.center?.lng, 10.7522)
        XCTAssertEqual(spec.viewport?.center?.lat, 59.9139)
        XCTAssertEqual(spec.viewport?.zoom, 5)

        guard case let .point(coordinate) = spec.features.first?.geometry else {
            return XCTFail("Expected point geometry")
        }
        XCTAssertEqual(coordinate.lng, 10.7522)
        XCTAssertEqual(coordinate.lat, 59.9139)

        guard case let .polyline(coordinates) = spec.features.last?.geometry else {
            return XCTFail("Expected polyline geometry")
        }
        XCTAssertEqual(coordinates.count, 2)
        XCTAssertEqual(coordinates[0].lng, 10.70)
        XCTAssertEqual(coordinates[0].lat, 59.91)
    }

    func testMapVisualizationSpecDecodesPlanarImageBoundsAndRevision() throws {
        let imageBase = mapObject([
            "kind": .string("image"),
            "url": .string("https://example.com/plan.png"),
            "bounds": mapObject([
                "minX": mapFloat(0),
                "minY": mapFloat(0),
                "maxX": mapFloat(1200),
                "maxY": mapFloat(800)
            ]),
            "intrinsicSize": mapObject([
                "width": mapFloat(2400),
                "height": mapFloat(1600)
            ]),
            "opacity": mapFloat(0.85)
        ])
        let viewport = mapObject([
            "bounds": mapObject([
                "minX": mapFloat(100),
                "minY": mapFloat(120),
                "maxX": mapFloat(900),
                "maxY": mapFloat(620)
            ])
        ])
        let polygonFeature = mapObject([
            "id": .string("zone-a"),
            "geometry": mapObject([
                "type": .string("polygon"),
                "coordinates": mapList([
                    mapList([mapFloat(120), mapFloat(140)]),
                    mapList([mapFloat(420), mapFloat(140)]),
                    mapList([mapFloat(420), mapFloat(360)]),
                    mapList([mapFloat(120), mapFloat(360)])
                ])
            ]),
            "label": .string("Zone A"),
            "selectable": .bool(true)
        ])
        let raw = mapObject([
            "coordinateSpace": .string("planar"),
            "base": imageBase,
            "viewport": viewport,
            "fit": .string("fitBase"),
            "features": mapList([polygonFeature]),
            "revision": .string("planar-rev-2")
        ])

        let spec = try XCTUnwrap(MapVisualizationSpec.decode(from: raw))
        XCTAssertEqual(spec.coordinateSpace, .planar)
        XCTAssertEqual(spec.fit, .fitBase)
        XCTAssertEqual(spec.revision, "planar-rev-2")

        guard case let .image(base)? = spec.base else {
            return XCTFail("Expected image base")
        }
        XCTAssertEqual(base.bounds.minX, 0)
        XCTAssertEqual(base.bounds.maxY, 800)
        XCTAssertEqual(base.intrinsicSize?.width, 2400)
        XCTAssertEqual(base.opacity, 0.85)

        XCTAssertEqual(spec.viewport?.bounds?.minX, 100)
        XCTAssertEqual(spec.viewport?.bounds?.maxY, 620)

        guard case let .polygon(coordinates) = spec.features.first?.geometry else {
            return XCTFail("Expected polygon geometry")
        }
        XCTAssertEqual(coordinates.count, 4)
        XCTAssertEqual(coordinates[0].x, 120)
        XCTAssertEqual(coordinates[0].y, 140)

        let reencoded = try XCTUnwrap(spec.valueType)
        let reparsed = try XCTUnwrap(MapVisualizationSpec.decode(from: reencoded))
        XCTAssertEqual(reparsed.revision, "planar-rev-2")
        guard case let .polygon(reparsedCoordinates) = reparsed.features.first?.geometry else {
            return XCTFail("Expected polygon geometry after reparse")
        }
        XCTAssertEqual(reparsedCoordinates[3].x, 120)
        XCTAssertEqual(reparsedCoordinates[3].y, 360)
    }

    func testTextAsyncContentFetchesFromDefaultPortholeForKeypathOnly() async throws {
        let previousVault = CellBase.defaultIdentityVault
        let previousResolver = CellBase.defaultCellResolver
        defer {
            CellBase.defaultIdentityVault = previousVault
            CellBase.defaultCellResolver = previousResolver
        }

        let vault = MockIdentityVault()
        let resolver = MockCellResolver()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver

        let owner = await vault.identity(for: "private", makeNewIfNotFound: true)!
        let cell = await GeneralCell(owner: owner)
        await cell.addInterceptForGet(requester: owner, key: "conferenceParticipantShell.state.workspace.title") { _, _ in
            .string("Conference Participant Portal")
        }
        try await resolver.registerNamedEmitCell(name: "Porthole", emitCell: cell, scope: .scaffoldUnique, identity: owner)

        let text = SkeletonText(keypath: "conferenceParticipantShell.state.workspace.title")
        let content = await text.asyncContent()
        XCTAssertEqual(content, "Conference Participant Portal")
    }

    func testTextAsyncContentFetchesFromCellURLKeypath() async throws {
        let previousVault = CellBase.defaultIdentityVault
        let previousResolver = CellBase.defaultCellResolver
        defer {
            CellBase.defaultIdentityVault = previousVault
            CellBase.defaultCellResolver = previousResolver
        }

        let vault = MockIdentityVault()
        let resolver = MockCellResolver()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver

        let owner = await vault.identity(for: "private", makeNewIfNotFound: true)!
        let cell = await GeneralCell(owner: owner)
        await cell.addInterceptForGet(requester: owner, key: "conferenceParticipantShell.state.access.headline") { _, _ in
            .string("Ownership & Access")
        }
        try await resolver.registerNamedEmitCell(name: "Porthole", emitCell: cell, scope: .scaffoldUnique, identity: owner)

        let text = SkeletonText(keypath: "cell:///Porthole/conferenceParticipantShell.state.access.headline")
        let content = await text.asyncContent()
        XCTAssertEqual(content, "Ownership & Access")
    }

    func testTextAsyncContentUsesExplicitRequesterWhenProvided() async throws {
        let previousVault = CellBase.defaultIdentityVault
        let previousResolver = CellBase.defaultCellResolver
        defer {
            CellBase.defaultIdentityVault = previousVault
            CellBase.defaultCellResolver = previousResolver
        }

        let vault = MockIdentityVault()
        let resolver = MockCellResolver()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver

        let sourceIdentity = await vault.identity(for: "conference-shell", makeNewIfNotFound: true)!
        let cell = await GeneralCell(owner: sourceIdentity)
        await cell.addInterceptForGet(requester: sourceIdentity, key: "conferenceParticipantShell.state.workspace.title") { _, _ in
            .string("Conference Participant Portal")
        }
        try await resolver.registerNamedEmitCell(
            name: "Porthole",
            emitCell: cell,
            scope: .scaffoldUnique,
            identity: sourceIdentity
        )

        let text = SkeletonText(keypath: "conferenceParticipantShell.state.workspace.title")
        let content = await text.asyncContent(requester: sourceIdentity)
        XCTAssertEqual(content, "Conference Participant Portal")
    }

    func testModifiersEncodeAndDecodeItemBoundKeypaths() throws {
        var modifiers = SkeletonModifiers()
        modifiers.hAlignmentKeypath = "bubbleAlignment"
        modifiers.backgroundKeypath = "bubbleBackground"
        modifiers.foregroundColorKeypath = "bubbleForeground"
        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)
        XCTAssertEqual(json["hAlignmentKeypath"] as? String, "bubbleAlignment")
        XCTAssertEqual(json["backgroundKeypath"] as? String, "bubbleBackground")
        XCTAssertEqual(json["foregroundColorKeypath"] as? String, "bubbleForeground")

        let decoded = try JSONDecoder().decode(SkeletonModifiers.self, from: data)
        XCTAssertEqual(decoded.hAlignmentKeypath, "bubbleAlignment")
        XCTAssertEqual(decoded.backgroundKeypath, "bubbleBackground")
        XCTAssertEqual(decoded.foregroundColorKeypath, "bubbleForeground")
    }

    func testModifiersDecodeLegacyJSONWithoutItemBoundKeypaths() throws {
        let legacyJSON = """
        {
          "hAlignment": "leading",
          "background": "#ffffff"
        }
        """
        let legacy = try JSONDecoder().decode(SkeletonModifiers.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.hAlignment, "leading")
        XCTAssertEqual(legacy.background, "#ffffff")
        XCTAssertNil(legacy.hAlignmentKeypath)
        XCTAssertNil(legacy.backgroundKeypath)
        XCTAssertNil(legacy.foregroundColorKeypath)
    }

    func testModifiersEncodeAndDecodePurposeRef() throws {
        var modifiers = SkeletonModifiers()
        modifiers.purposeRef = "purpose://game-workshop.project.create"
        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)
        XCTAssertEqual(json["purposeRef"] as? String, "purpose://game-workshop.project.create")

        let decoded = try JSONDecoder().decode(SkeletonModifiers.self, from: data)
        XCTAssertEqual(decoded.purposeRef, "purpose://game-workshop.project.create")

        // A Button carrying the purpose round-trips through the element enum too.
        var button = SkeletonButton(keypath: "gameHelper.ask", label: "Lag spill")
        button.modifiers = modifiers
        let element = SkeletonElement.Button(button)
        let elementData = try JSONEncoder().encode(element)
        let decodedElement = try JSONDecoder().decode(SkeletonElement.self, from: elementData)
        guard case .Button(let decodedButton) = decodedElement else {
            return XCTFail("expected Button, got \(decodedElement)")
        }
        XCTAssertEqual(decodedButton.modifiers?.purposeRef, "purpose://game-workshop.project.create")
    }

    func testModifiersWithoutPurposeRefStayUnchanged() throws {
        var modifiers = SkeletonModifiers()
        modifiers.styleRole = "chatComposer"
        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)
        XCTAssertNil(json["purposeRef"], "absent purposeRef must not be encoded")

        let legacy = try JSONDecoder().decode(SkeletonModifiers.self, from: Data("{\"styleRole\":\"chatComposer\"}".utf8))
        XCTAssertEqual(legacy.styleRole, "chatComposer")
        XCTAssertNil(legacy.purposeRef)
    }

    func testModifiersRejectBlankOrForeignPurposeRef() {
        for invalid in ["{\"purposeRef\":\"\"}", "{\"purposeRef\":\"   \"}", "{\"purposeRef\":\"game-workshop.project.create\"}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(SkeletonModifiers.self, from: Data(invalid.utf8)), invalid)
        }
    }

    /// purposeRef: purpose://purpose-refs.read-and-required (A6). A prefix is not
    /// enough: the ref must have the notation's form. Every case here starts with
    /// `purpose://` and was accepted before.
    func testModifiersRejectPurposeRefWithWrongForm() {
        let tooLong = "purpose://" + String(repeating: "a", count: 119)
        let cases = [
            "purpose://Game-Workshop.create",
            "purpose://game_workshop.create",
            "purpose://game-workshop/create",
            "purpose://game-workshop.",
            "purpose://game--workshop",
            "purpose://candidate.game-workshop.project.create",
            "purpose://draft.game-workshop",
            tooLong
        ]
        for ref in cases {
            let json = "{\"purposeRef\":\"\(ref)\"}"
            XCTAssertThrowsError(try JSONDecoder().decode(SkeletonModifiers.self, from: Data(json.utf8)), ref)
        }
        for ref in ["purpose://root", "purpose://prompt.unknown", "purpose://a." + String(repeating: "b", count: 116)] {
            let json = "{\"purposeRef\":\"\(ref)\"}"
            XCTAssertNoThrow(try JSONDecoder().decode(SkeletonModifiers.self, from: Data(json.utf8)), ref)
        }
    }

    func testModifiersEncodeStyleMetadata() throws {
        var modifiers = SkeletonModifiers()
        modifiers.styleRole = "chatComposer"
        modifiers.styleClasses = ["chat", "composer", "elevated"]
        modifiers.motionHint = .expand
        modifiers.motionSourceRole = "suggestion-card"
        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)
        XCTAssertEqual(json["styleRole"] as? String, "chatComposer")
        XCTAssertEqual(json["styleClasses"] as? [String], ["chat", "composer", "elevated"])
        XCTAssertEqual(json["motionHint"] as? String, "expand")
        XCTAssertEqual(json["motionSourceRole"] as? String, "suggestion-card")
    }

    func testModifiersEncodeAndDecodeWrap() throws {
        var modifiers = SkeletonModifiers()
        modifiers.wrap = true
        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)
        XCTAssertEqual(json["wrap"] as? Bool, true)

        let decoded = try JSONDecoder().decode(SkeletonModifiers.self, from: data)
        XCTAssertEqual(decoded.wrap, true)

        let legacyJSON = """
        {
          "styleRole": "interest-chip-row"
        }
        """
        let legacy = try JSONDecoder().decode(SkeletonModifiers.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.wrap)
    }

    func testModifiersDecodeMotionMetadataAndStayBackwardCompatible() throws {
        let motionJSON = """
        {
          "styleRole": "suggestion-card",
          "motionHint": "appear",
          "motionSourceRole": "chat-composer"
        }
        """
        let motion = try JSONDecoder().decode(SkeletonModifiers.self, from: Data(motionJSON.utf8))
        XCTAssertEqual(motion.styleRole, "suggestion-card")
        XCTAssertEqual(motion.motionHint, .appear)
        XCTAssertEqual(motion.motionSourceRole, "chat-composer")

        let oldJSON = """
        {
          "styleRole": "legacy-card",
          "styleClasses": ["compact"]
        }
        """
        let legacy = try JSONDecoder().decode(SkeletonModifiers.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(legacy.styleRole, "legacy-card")
        XCTAssertEqual(legacy.styleClasses, ["compact"])
        XCTAssertNil(legacy.motionHint)
        XCTAssertNil(legacy.motionSourceRole)
    }

    func testModifiersEncodeDragSourceMetadata() throws {
        var modifiers = SkeletonModifiers()
        modifiers.draggableRole = "person"
        modifiers.dragPayloadKeypath = "directory.state.selected.publicSafeDragPayload"
        modifiers.dragPreviewRole = "person-chip"
        modifiers.accessibilityDragLabel = "Dra person inn i chat"

        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)

        XCTAssertEqual(json["draggableRole"] as? String, "person")
        XCTAssertEqual(json["dragPayloadKeypath"] as? String, "directory.state.selected.publicSafeDragPayload")
        XCTAssertEqual(json["dragPreviewRole"] as? String, "person-chip")
        XCTAssertEqual(json["accessibilityDragLabel"] as? String, "Dra person inn i chat")
        XCTAssertNil(json["dropTargetRole"])
    }

    func testModifiersEncodeDropTargetMetadata() throws {
        var modifiers = SkeletonModifiers()
        modifiers.dropTargetRole = "chat-invite-slot"
        modifiers.acceptedDragRoles = ["person"]
        modifiers.dropTargetPayloadKeypath = "directory.state.selectedSlot"
        modifiers.dropActionKeypath = "chatHub.drop.receive"
        modifiers.dropIntents = ["add"]
        modifiers.dropValidationStateKeypath = "chatHub.state.drop.validationState"
        modifiers.dropDeniedReasonKeypath = "chatHub.state.drop.deniedReason"
        modifiers.accessibilityDropLabel = "Slipp her for å invitere til chat"

        let data = try JSONEncoder().encode(modifiers)
        let json = decodeJSONObject(data)

        XCTAssertEqual(json["dropTargetRole"] as? String, "chat-invite-slot")
        XCTAssertEqual(json["acceptedDragRoles"] as? [String], ["person"])
        XCTAssertEqual(json["dropTargetPayloadKeypath"] as? String, "directory.state.selectedSlot")
        XCTAssertEqual(json["dropActionKeypath"] as? String, "chatHub.drop.receive")
        XCTAssertEqual(json["dropIntents"] as? [String], ["add"])
        XCTAssertEqual(json["dropValidationStateKeypath"] as? String, "chatHub.state.drop.validationState")
        XCTAssertEqual(json["dropDeniedReasonKeypath"] as? String, "chatHub.state.drop.deniedReason")
        XCTAssertEqual(json["accessibilityDropLabel"] as? String, "Slipp her for å invitere til chat")
    }

    func testModifiersDecodeDragDropMetadataAndStayBackwardCompatible() throws {
        let json = """
        {
          "draggableRole": "component",
          "dragPayloadKeypath": "workspace.state.selected.publicSafeDragPayload",
          "dropTargetRole": "workspace-attach-slot",
          "acceptedDragRoles": ["component", "cell"],
          "dropTargetPayloadKeypath": "workspace.state.target",
          "dropActionKeypath": "workspace.drop.receive",
          "dropIntents": ["attach"]
        }
        """

        let modifiers = try JSONDecoder().decode(SkeletonModifiers.self, from: Data(json.utf8))

        XCTAssertEqual(modifiers.draggableRole, "component")
        XCTAssertEqual(modifiers.dragPayloadKeypath, "workspace.state.selected.publicSafeDragPayload")
        XCTAssertEqual(modifiers.dropTargetRole, "workspace-attach-slot")
        XCTAssertEqual(modifiers.acceptedDragRoles, ["component", "cell"])
        XCTAssertEqual(modifiers.dropTargetPayloadKeypath, "workspace.state.target")
        XCTAssertEqual(modifiers.dropActionKeypath, "workspace.drop.receive")
        XCTAssertEqual(modifiers.dropIntents, ["attach"])
        XCTAssertNil(modifiers.motionHint)
    }

    func testObjectEncodesWrapped() throws {
        let obj = SkeletonObject(elements: ["title": .Text(SkeletonText(text: "Hello"))])
        let data = try JSONEncoder().encode(obj)
        let json = decodeJSONObject(data)
        XCTAssertNotNil(json["Object"], "Expected wrapper key 'Object' to be present")
        XCTAssertNil(json["elements"], "Expected legacy 'elements' key to be absent at top level when wrapped")
    }

    func testObjectDecodesWrapped() throws {
        let json = """
        {
          "Object": {
            "elements": {
              "title": { "Text": { "text": "Hello" } }
            }
          }
        }
        """
        let data = json.data(using: .utf8)!
        let obj = try JSONDecoder().decode(SkeletonObject.self, from: data)
        XCTAssertEqual(obj.elements.count, 1)
    }

    func testObjectDecodesLegacyUnwrapped() throws {
        let json = """
        {
          "elements": {
            "title": { "Text": { "text": "Hello" } }
          }
        }
        """
        let data = json.data(using: .utf8)!
        let obj = try JSONDecoder().decode(SkeletonObject.self, from: data)
        XCTAssertEqual(obj.elements.count, 1)
    }

    func testListEncodesFlowElementSkeletonKey() throws {
        let list = SkeletonList(
            topic: "test.topic",
            keypath: "cell:///Porthole/test",
            flowElementSkeleton: SkeletonVStack(elements: [
                .Text(SkeletonText(text: "Item"))
            ])
        )
        let element = SkeletonElement.List(list)
        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let listJSON = json["List"] as? [String: Any]
        XCTAssertNotNil(listJSON?["flowElementSkeleton"], "Expected 'flowElementSkeleton' to be encoded with correct casing")
        XCTAssertNil(listJSON?["flowELementSkeleton"], "Unexpected misspelled 'flowELementSkeleton' key present")
    }

    func testListDecodesFlowElementSkeleton() throws {
        let json = """
        {
          "List": {
            "flowElementSkeleton": {
              "VStack": [
                { "Text": { "text": "Item" } }
              ]
            }
          }
        }
        """
        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .List(list) = element else {
            XCTFail("Expected List element")
            return
        }
        XCTAssertNotNil(list.flowElementSkeleton)
    }

    // U2/U3 — admin workbench, PDD 2026-09-04 (childrenKeypath, expandedStateKeypath, followTail)
    func testListEncodesTreeAndFollowTailFields() throws {
        var list = SkeletonList(topic: "scope", keypath: "workbench.scope", flowElementSkeleton: nil)
        list.childrenKeypath = "children"
        list.expandedStateKeypath = "workbench.expanded"
        list.followTail = true
        let data = try JSONEncoder().encode(SkeletonElement.List(list))
        let json = decodeJSONObject(data)
        let listJSON = json["List"] as? [String: Any]
        XCTAssertEqual(listJSON?["childrenKeypath"] as? String, "children")
        XCTAssertEqual(listJSON?["expandedStateKeypath"] as? String, "workbench.expanded")
        XCTAssertEqual(listJSON?["followTail"] as? Bool, true)
    }

    func testListDecodesTreeAndFollowTailFieldsAndOmitsThemWhenAbsent() throws {
        let withFields = """
        {"List":{"keypath":"workbench.scope","childrenKeypath":"children","expandedStateKeypath":"workbench.expanded","followTail":true}}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: withFields)
        guard case let .List(list) = decoded else { return XCTFail("Expected List") }
        XCTAssertEqual(list.childrenKeypath, "children")
        XCTAssertEqual(list.expandedStateKeypath, "workbench.expanded")
        XCTAssertEqual(list.followTail, true)

        let without = """
        {"List":{"keypath":"workbench.scope"}}
        """.data(using: .utf8)!
        let plain = try JSONDecoder().decode(SkeletonElement.self, from: without)
        guard case let .List(plainList) = plain else { return XCTFail("Expected List") }
        XCTAssertNil(plainList.childrenKeypath)
        XCTAssertNil(plainList.expandedStateKeypath)
        XCTAssertNil(plainList.followTail)
        let reencoded = decodeJSONObject(try JSONEncoder().encode(plain))
        let plainJSON = reencoded["List"] as? [String: Any]
        XCTAssertNil(plainJSON?["childrenKeypath"])
        XCTAssertNil(plainJSON?["followTail"])
    }

    func testListEncodesSelectionFields() throws {
        var list = SkeletonList(
            topic: "agreements",
            keypath: "cell:///Porthole/agreements",
            flowElementSkeleton: SkeletonVStack(elements: [
                .Text(SkeletonText(text: "Item"))
            ])
        )
        list.selectionMode = .single
        list.selectionValueKeypath = "agreementId"
        list.selectionStateKeypath = "workbench.selection.set"
        list.activationActionKeypath = "workbench.selection.open"
        list.selectionPayloadMode = .itemID
        list.allowsEmptySelection = false

        let element = SkeletonElement.List(list)
        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let listJSON = json["List"] as? [String: Any]

        XCTAssertEqual(listJSON?["selectionMode"] as? String, "single")
        XCTAssertEqual(listJSON?["selectionValueKeypath"] as? String, "agreementId")
        XCTAssertEqual(listJSON?["selectionStateKeypath"] as? String, "workbench.selection.set")
        XCTAssertEqual(listJSON?["activationActionKeypath"] as? String, "workbench.selection.open")
        XCTAssertEqual(listJSON?["selectionPayloadMode"] as? String, "item_id")
        XCTAssertEqual(listJSON?["allowsEmptySelection"] as? Bool, false)
    }

    func testListDecodesSelectionFields() throws {
        let json = """
        {
          "List": {
            "selectionMode": "multiple",
            "selectionValueKeypath": "entityId",
            "selectionActionKeypath": "entityBrowser.selection.set",
            "selectionPayloadMode": "selected_ids",
            "allowsEmptySelection": true
          }
        }
        """

        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .List(list) = element else {
            XCTFail("Expected List element")
            return
        }

        XCTAssertEqual(list.selectionMode, .multiple)
        XCTAssertEqual(list.selectionValueKeypath, "entityId")
        XCTAssertEqual(list.selectionActionKeypath, "entityBrowser.selection.set")
        XCTAssertEqual(list.selectionPayloadMode, .selectedIDs)
        XCTAssertEqual(list.allowsEmptySelection, true)
    }

    func testListDecodeFallsBackForIDSelectionPayloadWithoutSelectionValueKeypath() throws {
        let json = """
        {
          "List": {
            "selectionMode": "single",
            "selectionPayloadMode": "item_id"
          }
        }
        """

        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Unsupported(unsupported) = element else {
            XCTFail("Expected unsupported fallback for invalid List schema")
            return
        }

        XCTAssertEqual(unsupported.elementType, "List")
        XCTAssertTrue(unsupported.reason?.contains("missingSelectionValueKeypath") == true)
    }

    func testListEncodeRejectsIDSelectionPayloadWithoutSelectionValueKeypath() throws {
        var list = SkeletonList(topic: "agreements", keypath: "cell:///Porthole/agreements", flowElementSkeleton: nil)
        list.selectionMode = .single
        list.selectionPayloadMode = .itemID

        XCTAssertThrowsError(try JSONEncoder().encode(SkeletonElement.List(list)))
    }

    func testListBuildsSingleSelectionPayloadWithIDValue() throws {
        var list = SkeletonList(topic: "agreements", keypath: "cell:///Porthole/agreements", flowElementSkeleton: nil)
        list.selectionMode = .single
        list.selectionValueKeypath = "agreementId"
        list.selectionPayloadMode = .itemID

        let rows: [ValueType] = [
            .object(["agreementId": .string("agreement-1"), "status": .string("active")]),
            .object(["agreementId": .string("agreement-2"), "status": .string("draft")])
        ]

        let payload = try list.selectionPayload(trigger: .select, rows: rows, selectedIndices: [1])
        guard case let .object(object) = payload else {
            XCTFail("Expected object payload")
            return
        }

        guard case let .string(selectionMode)? = object["selectionMode"],
              case let .string(trigger)? = object["trigger"],
              case let .integer(selectedIndex)? = object["selectedIndex"],
              case let .string(selectedValue)? = object["selected"] else {
            XCTFail("Expected single-select payload fields")
            return
        }

        XCTAssertEqual(selectionMode, "single")
        XCTAssertEqual(trigger, "select")
        XCTAssertEqual(selectedIndex, 1)
        XCTAssertEqual(selectedValue, "agreement-2")
    }

    func testListBuildsMultiSelectionPayloadInSourceOrder() throws {
        var list = SkeletonList(topic: "entities", keypath: "cell:///Porthole/entities", flowElementSkeleton: nil)
        list.selectionMode = .multiple
        list.selectionValueKeypath = "entityId"
        list.selectionPayloadMode = .selectedIDs

        let rows: [ValueType] = [
            .object(["entityId": .string("entity-a")]),
            .object(["entityId": .string("entity-b")]),
            .object(["entityId": .string("entity-c")])
        ]

        let payload = try list.selectionPayload(trigger: .select, rows: rows, selectedIndices: [2, 0])
        guard case let .object(object) = payload else {
            XCTFail("Expected object payload")
            return
        }
        guard case let .list(indices)? = object["selectedIndices"],
              case let .list(selected)? = object["selected"] else {
            XCTFail("Expected list payload values")
            return
        }

        let selectedIndices = indices.compactMap { value -> Int? in
            guard case let .integer(index) = value else { return nil }
            return index
        }
        let selectedIDs = selected.compactMap { value -> String? in
            guard case let .string(id) = value else { return nil }
            return id
        }

        XCTAssertEqual(selectedIndices, [0, 2])
        XCTAssertEqual(selectedIDs, ["entity-a", "entity-c"])
    }

    func testReferenceEncodesFlowElementSkeletonKey() throws {
        var reference = SkeletonCellReference(keypath: "cell:///Porthole/test", topic: "test")
        reference.flowElementSkeleton = SkeletonVStack(elements: [
            .Text(SkeletonText(text: "Item"))
        ])
        let element = SkeletonElement.Reference(reference)
        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let refJSON = json["Reference"] as? [String: Any]
        XCTAssertNotNil(refJSON?["flowElementSkeleton"], "Expected 'flowElementSkeleton' to be encoded with correct casing")
        XCTAssertNil(refJSON?["flowELementSkeleton"], "Unexpected misspelled 'flowELementSkeleton' key present")
    }

    func testReferenceDecodesFlowElementSkeleton() throws {
        let json = """
        {
          "Reference": {
            "topic": "test",
            "keypath": "cell:///Porthole/test",
            "flowElementSkeleton": {
              "VStack": [
                { "Text": { "text": "Item" } }
              ]
            }
          }
        }
        """
        let data = json.data(using: .utf8)!
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Reference(reference) = element else {
            XCTFail("Expected Reference element")
            return
        }
        XCTAssertNotNil(reference.flowElementSkeleton)
    }

    func testVisibilityModifierEncodesAndDecodes() throws {
        var modifiers = SkeletonModifiers()
        modifiers.visibility = SkeletonVisibilityRule(
            when: SkeletonCondition(
                keypath: "chat.intent.kind",
                equals: .string("invite")
            )
        )
        var skeletonText = SkeletonText(text: "Invite helper")
        skeletonText.modifiers = modifiers
        let element = SkeletonElement.Text(skeletonText)

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let textJSON = json["Text"] as? [String: Any]
        let modifiersJSON = textJSON?["modifiers"] as? [String: Any]
        let visibilityJSON = modifiersJSON?["visibility"] as? [String: Any]
        let whenJSON = visibilityJSON?["when"] as? [String: Any]
        XCTAssertEqual(whenJSON?["keypath"] as? String, "chat.intent.kind")
        XCTAssertEqual(whenJSON?["equals"] as? String, "invite")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Text(text) = decoded else {
            XCTFail("Expected Text element")
            return
        }
        let matchingRoot: ValueType = .object([
            "chat": .object([
                "intent": .object([
                    "kind": .string("invite")
                ])
            ])
        ])
        let nonMatchingRoot: ValueType = .object([
            "chat": .object([
                "intent": .object([
                    "kind": .string("poll")
                ])
            ])
        ])

        XCTAssertEqual(text.modifiers?.visibility?.isVisible(root: matchingRoot), true)
        XCTAssertEqual(text.modifiers?.visibility?.isVisible(root: nonMatchingRoot), false)
    }

    func testPresentationModifierEncodesAndDecodes() throws {
        var modifiers = SkeletonModifiers()
        modifiers.visibility = SkeletonVisibilityRule(
            when: SkeletonCondition(
                keypath: "workItems.state.selectedItemIsOpen",
                equals: .bool(true)
            )
        )
        modifiers.presentation = SkeletonPresentation(
            kind: .drawer,
            placement: .trailing,
            closeActionKeypath: "workItems.clearSelection",
            openStateKeypath: "workItems.state.selectedItemIsOpen",
            dismissOnBackdrop: false,
            backdropStyle: SkeletonBackdropStyle.none,
            escapeKeyBehavior: .closeAction,
            focusTrap: false,
            anchorRole: "work-item-card",
            anchorKeypath: "workItems.state.selectedItemID",
            zIndex: 10,
            mobileFallback: SkeletonPresentationFallback(kind: .sheet, placement: .bottom),
            accessibilityLabel: "Card details"
        )
        var section = SkeletonSection(content: [
            .Text(SkeletonText(text: "Card details"))
        ])
        section.modifiers = modifiers
        let element = SkeletonElement.Section(section)

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let sectionJSON = json["Section"] as? [String: Any]
        let modifiersJSON = sectionJSON?["modifiers"] as? [String: Any]
        let presentationJSON = modifiersJSON?["presentation"] as? [String: Any]
        XCTAssertEqual(presentationJSON?["kind"] as? String, "drawer")
        XCTAssertEqual(presentationJSON?["placement"] as? String, "trailing")
        XCTAssertEqual(presentationJSON?["closeActionKeypath"] as? String, "workItems.clearSelection")
        XCTAssertEqual(presentationJSON?["openStateKeypath"] as? String, "workItems.state.selectedItemIsOpen")
        XCTAssertEqual(presentationJSON?["dismissOnBackdrop"] as? Bool, false)
        XCTAssertEqual(presentationJSON?["backdropStyle"] as? String, "none")
        XCTAssertEqual(presentationJSON?["escapeKeyBehavior"] as? String, "closeAction")
        XCTAssertEqual(presentationJSON?["focusTrap"] as? Bool, false)
        XCTAssertEqual(presentationJSON?["anchorRole"] as? String, "work-item-card")
        XCTAssertEqual(presentationJSON?["anchorKeypath"] as? String, "workItems.state.selectedItemID")
        XCTAssertEqual(presentationJSON?["zIndex"] as? Int, 10)
        XCTAssertEqual(presentationJSON?["accessibilityLabel"] as? String, "Card details")

        let mobileFallbackJSON = presentationJSON?["mobileFallback"] as? [String: Any]
        XCTAssertEqual(mobileFallbackJSON?["kind"] as? String, "sheet")
        XCTAssertEqual(mobileFallbackJSON?["placement"] as? String, "bottom")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .Section(decodedSection) = decoded else {
            XCTFail("Expected Section element")
            return
        }
        let presentation = try XCTUnwrap(decodedSection.modifiers?.presentation)
        XCTAssertEqual(presentation.kind, .drawer)
        XCTAssertEqual(presentation.placement, .trailing)
        XCTAssertEqual(presentation.closeActionKeypath, "workItems.clearSelection")
        XCTAssertEqual(presentation.openStateKeypath, "workItems.state.selectedItemIsOpen")
        XCTAssertEqual(presentation.dismissOnBackdrop, false)
        XCTAssertEqual(presentation.backdropStyle, SkeletonBackdropStyle.none)
        XCTAssertEqual(presentation.escapeKeyBehavior, .closeAction)
        XCTAssertEqual(presentation.focusTrap, false)
        XCTAssertEqual(presentation.anchorRole, "work-item-card")
        XCTAssertEqual(presentation.anchorKeypath, "workItems.state.selectedItemID")
        XCTAssertEqual(presentation.zIndex, 10)
        XCTAssertEqual(presentation.mobileFallback?.kind, .sheet)
        XCTAssertEqual(presentation.mobileFallback?.placement, .bottom)
        XCTAssertEqual(presentation.accessibilityLabel, "Card details")
    }

    func testMalformedPresentationModifierDecodesLossilyWithoutBreakingVisibility() throws {
        let json = """
        {
          "Text": {
            "text": "Presented helper",
            "modifiers": {
              "visibility": {
                "when": {
                  "keypath": "state.ready",
                  "equals": true
                }
              },
              "presentation": {
                "kind": "popup",
                "placement": "trailing"
              }
            }
          }
        }
        """

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case let .Text(text) = decoded else {
            XCTFail("Expected Text element")
            return
        }

        let root: ValueType = .object([
            "state": .object([
                "ready": .bool(true)
            ])
        ])
        XCTAssertNil(text.modifiers?.presentation)
        XCTAssertTrue(text.modifiers?.visibility?.isVisible(root: root) ?? false)
    }

    func testVisibilityConditionSupportsLogicalOperatorsAndContains() throws {
        let root: ValueType = .object([
            "nearby": .object([
                "available": .bool(true),
                "permission": .string("granted"),
                "capabilities": .list([.string("scanner"), .string("radar")])
            ])
        ])

        let condition = SkeletonCondition(
            allOf: [
                SkeletonCondition(keypath: "nearby.available", equals: .bool(true)),
                SkeletonCondition(
                    anyOf: [
                        SkeletonCondition(keypath: "nearby.permission", equals: .string("granted")),
                        SkeletonCondition(keypath: "nearby.permission", equals: .string("prompt"))
                    ]
                ),
                SkeletonCondition(keypath: "nearby.capabilities", contains: .string("scanner")),
                SkeletonCondition(not: SkeletonCondition(keypath: "nearby.permission", equals: .string("denied")))
            ]
        )

        XCTAssertTrue(condition.evaluate(root: root))
    }

    func testVisibilityConditionSupportsInValuesAndExists() throws {
        let root: ValueType = .object([
            "provider": .object([
                "mode": .string("local")
            ])
        ])
        let condition = SkeletonCondition(
            allOf: [
                SkeletonCondition(keypath: "provider.mode", exists: true),
                SkeletonCondition(keypath: "provider.mode", inValues: [.string("local"), .string("approvedExternal")])
            ]
        )
        let missingCondition = SkeletonCondition(keypath: "provider.route", exists: true)

        XCTAssertTrue(condition.evaluate(root: root))
        XCTAssertFalse(missingCondition.evaluate(root: root))
    }

    func testVisibilityConditionUsesItemScope() throws {
        let root: ValueType = .object([
            "status": .string("root")
        ])
        let item: ValueType = .object([
            "status": .string("selected")
        ])
        let condition = SkeletonCondition(
            scope: .item,
            keypath: "status",
            equals: .string("selected")
        )

        XCTAssertTrue(condition.evaluate(root: root, item: item))
        XCTAssertFalse(condition.evaluate(root: root))
    }

    func testVisibilityConditionFailsClosedWhenMalformed() throws {
        let root: ValueType = .object([
            "status": .string("ready")
        ])
        let malformed = SkeletonCondition()
        let missingEquals = SkeletonCondition(keypath: "missing.value", equals: .string("ready"))
        let missingNotEquals = SkeletonCondition(keypath: "missing.value", notEquals: .string("ready"))

        XCTAssertFalse(malformed.evaluate(root: root))
        XCTAssertFalse(missingEquals.evaluate(root: root))
        XCTAssertFalse(missingNotEquals.evaluate(root: root))
    }

    func testVisibilityConditionMalformedJSONDecodesAndFailsClosed() throws {
        let json = """
        {
          "Text": {
            "text": "Bad visibility",
            "modifiers": {
              "visibility": {
                "when": {
                  "scope": "session",
                  "keypath": "state.ready",
                  "equals": true
                }
              }
            }
          }
        }
        """

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case let .Text(text) = decoded else {
            XCTFail("Expected Text element")
            return
        }

        let root: ValueType = .object([
            "state": .object([
                "ready": .bool(true)
            ])
        ])
        XCTAssertFalse(text.modifiers?.visibility?.isVisible(root: root) ?? true)
    }

    func testMalformedVisibilityRuleDecodesAndFailsClosed() throws {
        let json = """
        {
          "Text": {
            "text": "Bad visibility",
            "modifiers": {
              "visibility": "bad"
            }
          }
        }
        """

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case let .Text(text) = decoded else {
            XCTFail("Expected Text element")
            return
        }

        XCTAssertFalse(text.modifiers?.visibility?.isVisible() ?? true)
    }

    func testUnknownConditionalWrapperDecodesAsUnsupportedElement() throws {
        let json = """
        {
          "Conditional": {
            "when": { "keypath": "state.ready", "equals": true },
            "then": [
              { "Text": { "text": "Ready" } }
            ]
          }
        }
        """

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case let .Unsupported(unsupported) = decoded else {
            XCTFail("Expected unsupported fallback for unknown skeleton element")
            return
        }

        XCTAssertEqual(unsupported.elementType, "Conditional")
        XCTAssertEqual(unsupported.reason, "Unknown skeleton element type")
    }

    func testNavigationBarEncodeDecodeWrapped() throws {
        let element = SkeletonElement.NavigationBar(SkeletonNavigationBar(
            activeStateKeypath: "arendalsukaParticipant.participant.activeTab",
            items: [
                SkeletonNavigationBarItem(
                    keypath: "",
                    label: "CoPilot",
                    url: "/porthole?configurationName=Co-Pilot%20Chat",
                    activeConfigurationName: "Co-Pilot Chat",
                    icon: "message"
                ),
                SkeletonNavigationBarItem(
                    keypath: "arendalsukaParticipant.participant.setActiveTab",
                    label: "Program",
                    payload: .string("program"),
                    activeValue: "program"
                ),
                SkeletonNavigationBarItem(
                    keypath: "arendalsukaParticipant.participant.setActiveTab",
                    label: "Møter",
                    payload: .string("chat"),
                    activeValue: "chat"
                )
            ]
        ))

        let data = try JSONEncoder().encode(element)
        let json = decodeJSONObject(data)
        let navigationBarJSON = json["NavigationBar"] as? [String: Any]
        XCTAssertEqual(navigationBarJSON?["activeStateKeypath"] as? String, "arendalsukaParticipant.participant.activeTab")
        let itemsJSON = navigationBarJSON?["items"] as? [[String: Any]]
        XCTAssertEqual(itemsJSON?.count, 3)
        XCTAssertEqual(itemsJSON?.first?["url"] as? String, "/porthole?configurationName=Co-Pilot%20Chat")
        XCTAssertEqual(itemsJSON?.first?["activeConfigurationName"] as? String, "Co-Pilot Chat")
        XCTAssertEqual(itemsJSON?[1]["activeValue"] as? String, "program")
        XCTAssertEqual(itemsJSON?.first?["icon"] as? String, "message")
        XCTAssertNil(itemsJSON?[1]["icon"], "Legacy text-only items omit the optional field.")

        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
        guard case let .NavigationBar(navigationBar) = decoded else {
            XCTFail("Expected NavigationBar element")
            return
        }
        XCTAssertEqual(navigationBar.activeStateKeypath, "arendalsukaParticipant.participant.activeTab")
        XCTAssertEqual(navigationBar.items.map(\.label), ["CoPilot", "Program", "Møter"])
        XCTAssertEqual(navigationBar.items[0].activeConfigurationName, "Co-Pilot Chat")
        XCTAssertEqual(navigationBar.items[0].icon, "message")
        XCTAssertNil(navigationBar.items[1].icon)
        XCTAssertNil(navigationBar.items[0].activeValue)
        XCTAssertEqual(navigationBar.items[1].activeValue, "program")
        XCTAssertNil(navigationBar.items[1].activeConfigurationName)
    }

    func testNavigationBarDirectDecodeSupportsWrappedTypePayload() throws {
        let json = """
        {
          "NavigationBar": {
            "activeStateKeypath": "state.activeTab",
            "items": [
              { "keypath": "state.setActiveTab", "label": "Program", "activeValue": "program" }
            ]
          }
        }
        """
        let bar = try JSONDecoder().decode(SkeletonNavigationBar.self, from: Data(json.utf8))
        XCTAssertEqual(bar.activeStateKeypath, "state.activeTab")
        XCTAssertEqual(bar.items.first?.label, "Program")
        XCTAssertEqual(bar.items.first?.activeValue, "program")
    }

    func testNavigationBarItemDistinguishesInPageActionFromCrossConfigurationNavigation() throws {
        let crossConfigurationItem = SkeletonNavigationBarItem(
            keypath: "",
            label: "CoPilot",
            url: "https://example.com/porthole?configurationName=Co-Pilot%20Chat",
            activeConfigurationName: "Co-Pilot Chat"
        )
        XCTAssertTrue(SkeletonButtonNavigation.isNavigationButton(crossConfigurationItem.asSkeletonButton()))

        let inPageItem = SkeletonNavigationBarItem(
            keypath: "arendalsukaParticipant.participant.setActiveTab",
            label: "Program",
            payload: .string("program"),
            activeValue: "program"
        )
        XCTAssertFalse(SkeletonButtonNavigation.isNavigationButton(inPageItem.asSkeletonButton()))
    }

    func testNavigationBarItemDecodesWithoutOptionalActiveFields() throws {
        let json = """
        { "keypath": "state.action", "label": "Untracked" }
        """
        let item = try JSONDecoder().decode(SkeletonNavigationBarItem.self, from: Data(json.utf8))
        XCTAssertNil(item.activeValue)
        XCTAssertNil(item.activeConfigurationName)
        XCTAssertNil(item.url)
        XCTAssertNil(item.icon)
        XCTAssertNil(decodeJSONObject(try JSONEncoder().encode(item))["icon"])
    }

    func testNavigationBarIconPreservesButtonActionBindings() throws {
        let json = """
        {
          "keypath": "state.select", "label": "Program", "icon": "calendar",
          "url": "cell:///Program", "payload": "program",
          "keypathKeypath": "state.actionPath", "labelKeypath": "state.actionLabel",
          "payloadKeypath": "state.actionPayload", "activeValue": "program"
        }
        """
        let item = try JSONDecoder().decode(SkeletonNavigationBarItem.self, from: Data(json.utf8))
        let button = item.asSkeletonButton()
        XCTAssertEqual(button.icon, "calendar")
        XCTAssertEqual(button.keypath, "state.select")
        XCTAssertEqual(button.label, "Program")
        XCTAssertEqual(button.url, "cell:///Program")
        XCTAssertEqual(button.keypathKeypath, "state.actionPath")
        XCTAssertEqual(button.labelKeypath, "state.actionLabel")
        XCTAssertEqual(button.payloadKeypath, "state.actionPayload")
        guard case .string(let payload) = button.payload else {
            return XCTFail("Navigation item lost its action payload")
        }
        XCTAssertEqual(payload, "program")
        XCTAssertFalse(SkeletonButtonNavigation.isNavigationButton(button))
        let invalid = json.replacingOccurrences(of: "\"icon\": \"calendar\"", with: "\"icon\": 42")
        XCTAssertThrowsError(try JSONDecoder().decode(SkeletonNavigationBarItem.self, from: Data(invalid.utf8)))
    }
}

private extension SkeletonElement {
    func specificationJSON() throws -> String? {
        guard case let .Visualization(visualization) = self else {
            return nil
        }
        return try visualization.spec?.jsonString()
    }
}

// WP-R1 / T-F1. Portable fixtures are also available to WP-R2 and WP-R3.
extension SkeletonTests {
    private func wpR1Fixture(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("fixtures/skeleton-wp-r1/\(name).json"))
    }

    private func wpR1JSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func wpR1UnsupportedReasons(_ element: SkeletonElement) -> [String] {
        // Audit descends all children, including row/header/footer contexts.
        SkeletonReachabilityAudit.audit(element).filter { $0.kind == .unsupportedElement }.map(\.detail)
    }

    private func wpR1AssertRoundTrip(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let element = try JSONDecoder().decode(SkeletonElement.self, from: data)
        XCTAssertTrue(wpR1UnsupportedReasons(element).isEmpty, "Unexpected Unsupported", file: file, line: line)
        let encoded = try JSONEncoder().encode(element)
        XCTAssertEqual(try wpR1JSON(JSONSerialization.jsonObject(with: encoded)),
                       try wpR1JSON(JSONSerialization.jsonObject(with: data)),
                       "Lost or changed fields", file: file, line: line)
        let again = try JSONDecoder().decode(SkeletonElement.self, from: encoded)
        XCTAssertTrue(wpR1UnsupportedReasons(again).isEmpty, file: file, line: line)
    }

    func testWPR1TreeAndEveryModifierRoundTripWithoutUnsupportedOrFieldLoss() throws {
        try wpR1AssertRoundTrip(wpR1Fixture("tree"))
        let decoded = try JSONDecoder().decode(SkeletonElement.self, from: wpR1Fixture("tree"))
        guard case .Tree(let tree) = decoded else { return XCTFail("Expected Tree") }
        XCTAssertEqual(tree.rowSkeleton.elements.count, 2)
        XCTAssertEqual(tree.selectionActionKeypath, "tree.select")
        XCTAssertEqual(tree.expansionActionKeypath, "tree.expand")
        XCTAssertEqual(tree.leadingInsetKeypath, "leadingInset")
        XCTAssertEqual(tree.levelKeypath, "level")
        XCTAssertEqual(tree.modifiers?.lineHeightMultiple, 15.0 / 11.0)
    }

    func testWPR1ComponentRoundTripAndIndependentInstanceIdentity() throws {
        try wpR1AssertRoundTrip(wpR1Fixture("component"))
        let first = try JSONDecoder().decode(SkeletonComponentSurface.self, from: wpR1Fixture("component"))
        var second = first
        second.instanceID = "mount-program-b"
        second.variant = .inline
        let data = try JSONEncoder().encode(SkeletonElement.VStack(.init(elements: [.ComponentSurface(first), .ComponentSurface(second)])))
        guard case .VStack(let stack) = try JSONDecoder().decode(SkeletonElement.self, from: data),
              case .ComponentSurface(let a) = stack.elements[0], case .ComponentSurface(let b) = stack.elements[1] else {
            return XCTFail("Instances lost during round-trip")
        }
        XCTAssertEqual(a.sourceKeypath, b.sourceKeypath)
        XCTAssertNotEqual(a.instanceID, b.instanceID)
        XCTAssertEqual(a.instanceID, first.instanceID)
        XCTAssertEqual(b.instanceID, second.instanceID)
        XCTAssertEqual(b.variant, .inline)
    }

    private struct MountFixture: Decodable {
        struct Root: Decodable {
            let title: String
            let subtitle: String
            let mounts: [String: SkeletonComponentMount]
        }
        struct Update: Decodable { let sourceKeypath: String; let value: SkeletonComponentMount }
        struct Expected: Decodable {
            struct Display: Decodable, Equatable { let title: String; let subtitle: String }
            struct Action: Decodable {
                struct Trigger: Decodable { let instanceID: String; let keypath: String }
                struct Dispatch: Decodable {
                    let sourceCellEndpoint: String
                    let keypath: String
                    let payload: ValueType
                    let mount: [String: String]
                }
                let trigger: Trigger
                let dispatch: Dispatch
            }
            let initial: [String: Display]
            let actions: [Action]
            let afterUpdates: [String: Display]
            let unchangedInstanceIDs: [String]
            let remountedInstanceIDs: [String]
            let unchangedMounts: [String]
            let unchangedDefinition: Bool
        }
        let hostCellEndpoint: String
        let skeleton: SkeletonElement
        let initialRoot: Root
        let sourceUpdates: [Update]
        let expected: Expected
    }

    private func wpR1MountFixture() throws -> MountFixture {
        try JSONDecoder().decode(MountFixture.self, from: wpR1Fixture("component-mount-two-instances"))
    }

    private func wpR1Encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    func testWPR1ComponentMountRoundTripPreservesEveryField() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Fixture("component-mount-two-instances")) as? [String: Any])
        let root = try XCTUnwrap(json["initialRoot"] as? [String: Any])
        let mounts = try XCTUnwrap(root["mounts"] as? [String: Any])
        let updates = try XCTUnwrap(json["sourceUpdates"] as? [[String: Any]])
        for raw in Array(mounts.values) + updates.compactMap({ $0["value"] }) {
            let data = try wpR1JSON(raw)
            let mount = try JSONDecoder().decode(SkeletonComponentMount.self, from: data)
            XCTAssertTrue(wpR1UnsupportedReasons(mount.skeleton).isEmpty)
            XCTAssertEqual(try wpR1JSON(JSONSerialization.jsonObject(with: wpR1Encoded(mount))), data)
            let again = try JSONDecoder().decode(SkeletonComponentMount.self, from: wpR1Encoded(mount))
            XCTAssertEqual(try wpR1Encoded(again), try wpR1Encoded(mount))
        }
    }

    func testWPR1ComponentMountDefinitionsAreByteIdenticalAcrossInstancesAndItemUpdate() throws {
        let fixture = try wpR1MountFixture()
        let a = try XCTUnwrap(fixture.initialRoot.mounts["A"])
        let b = try XCTUnwrap(fixture.initialRoot.mounts["B"])
        let update = try XCTUnwrap(fixture.sourceUpdates.first)
        for mount in [b, update.value] {
            XCTAssertEqual(mount.componentID, a.componentID)
            XCTAssertEqual(mount.revision, a.revision)
            // Compare actual serialized bytes, including every nested field.
            XCTAssertEqual(try wpR1Encoded(mount.skeleton), try wpR1Encoded(a.skeleton))
        }
        XCTAssertNotEqual(try wpR1Encoded(a.item), try wpR1Encoded(b.item))
        XCTAssertNotEqual(try wpR1Encoded(a.item), try wpR1Encoded(update.value.item))
        guard case .VStack(let definition) = a.skeleton,
              case .Text(let title) = definition.elements[0],
              case .Text(let subtitle) = definition.elements[1],
              case .Button(let button) = definition.elements[2] else { return XCTFail("Definition lost") }
        XCTAssertEqual(title.keypath, "title")
        XCTAssertEqual(subtitle.keypath, "subtitle")
        XCTAssertEqual(button.keypath, "actions.refresh", "Never rewrite keypaths per instance")
    }

    func testWPR1ComponentMountSharedRendererOracleHasConsistentBindingsActionsAndUpdate() throws {
        // Validate the shared oracle; actual reads, dispatch and identity retention
        // must still be executed by both renderers in T-F3.
        let fixture = try wpR1MountFixture()
        guard case .VStack(let surface) = fixture.skeleton else { return XCTFail("Expected two surfaces") }
        XCTAssertEqual(surface.elements.count, 2)
        var ids: [String] = []
        for element in surface.elements {
            guard case .ComponentSurface(let mountSurface) = element else { return XCTFail("Missing surface") }
            let instanceID = try XCTUnwrap(mountSurface.instanceID)
            ids.append(instanceID)
            XCTAssertEqual(mountSurface.sourceKeypath, "mounts.\(instanceID)")
            let mount = try XCTUnwrap(fixture.initialRoot.mounts[instanceID])
            let expected = try XCTUnwrap(fixture.expected.initial[instanceID])
            XCTAssertEqual(try wpR1Encoded(mount.item), try wpR1Encoded(["title": expected.title]))
            XCTAssertEqual(expected.subtitle, fixture.initialRoot.subtitle)
            XCTAssertNotEqual(expected.title, fixture.initialRoot.title)
        }
        XCTAssertEqual(ids, ["A", "B"])
        XCTAssertEqual(fixture.expected.initial["A"]?.title, "Program")
        XCTAssertEqual(fixture.expected.initial["B"]?.title, "Sesjoner")
        XCTAssertEqual(fixture.expected.unchangedInstanceIDs, ids)
        XCTAssertTrue(fixture.expected.remountedInstanceIDs.isEmpty)
        XCTAssertEqual(fixture.expected.unchangedMounts, ["B"])
        XCTAssertTrue(fixture.expected.unchangedDefinition)
        XCTAssertEqual(fixture.sourceUpdates.count, 1)
        let update = try XCTUnwrap(fixture.sourceUpdates.first)
        XCTAssertEqual(update.sourceKeypath, "mounts.A")
        XCTAssertEqual(try wpR1Encoded(update.value.item), try wpR1Encoded(["title": "Program oppdatert"]))
        XCTAssertEqual(fixture.expected.afterUpdates["A"]?.title, "Program oppdatert")
        XCTAssertEqual(fixture.expected.afterUpdates["A"]?.subtitle, fixture.initialRoot.subtitle)
        XCTAssertEqual(fixture.expected.afterUpdates["B"], fixture.expected.initial["B"])
        XCTAssertEqual(fixture.expected.actions.count, 1)
        let action = try XCTUnwrap(fixture.expected.actions.first)
        XCTAssertEqual(action.trigger.instanceID, "A")
        let a = try XCTUnwrap(fixture.initialRoot.mounts[action.trigger.instanceID])
        guard case .VStack(let definition) = a.skeleton,
              case .Button(let button)? = definition.elements.last else { return XCTFail("Missing action") }
        XCTAssertEqual(action.trigger.keypath, button.keypath)
        XCTAssertEqual(action.dispatch.keypath, button.keypath)
        XCTAssertEqual(action.dispatch.sourceCellEndpoint, a.sourceCellEndpoint)
        XCTAssertNotEqual(action.dispatch.sourceCellEndpoint, fixture.hostCellEndpoint)
        XCTAssertEqual(action.dispatch.mount, ["instanceID": "A", "componentID": a.componentID, "revision": a.revision])
        XCTAssertEqual(try wpR1Encoded(action.dispatch.payload), try wpR1Encoded(button.payload))
        XCTAssertEqual(try wpR1Encoded(action.dispatch.payload),
                       try wpR1Encoded(["reason": "manual", "instanceID": "user-payload"]))
    }

    func testWPR1ComponentMountNegativeFixturesRejectWithFieldName() throws {
        struct Fixture: Decodable { let name: String; let field: String; let mount: ValueType }
        let fixtures = try JSONDecoder().decode([Fixture].self, from: wpR1Fixture("negative-component-mounts"))
        XCTAssertEqual(fixtures.count, 35)
        for fixture in fixtures {
            XCTAssertThrowsError(try JSONDecoder().decode(SkeletonComponentMount.self, from: wpR1Encoded(fixture.mount)), fixture.name) {
                XCTAssertTrue(String(describing: $0).contains(fixture.field), "\(fixture.name): \($0)")
            }
        }
    }

    func testWPR1ComponentMountOptionalItemAndProgrammaticValidation() throws {
        var mount = try XCTUnwrap(wpR1MountFixture().initialRoot.mounts["A"])
        mount.item = nil
        let missing = try JSONDecoder().decode(SkeletonComponentMount.self, from: wpR1Encoded(mount))
        XCTAssertNil(missing.item)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Encoded(mount)) as? [String: Any])
        json["item"] = NSNull()
        XCTAssertNil(try JSONDecoder().decode(SkeletonComponentMount.self, from: wpR1JSON(json)).item)
        // ValueType? is not restricted to object items.
        for item in [ValueType.string("value"), .integer(3), .bool(false), .list([.string("row")])] {
            mount.item = item
            let again = try JSONDecoder().decode(SkeletonComponentMount.self, from: wpR1Encoded(mount))
            XCTAssertEqual(try wpR1Encoded(again.item), try wpR1Encoded(item))
        }
        for field in ["componentID", "revision", "sourceCellEndpoint", "skeleton"] {
            var invalid = mount
            switch field {
            case "componentID": invalid.componentID = " \n"
            case "revision": invalid.revision = ""
            case "sourceCellEndpoint": invalid.sourceCellEndpoint = "\t"
            default: invalid.skeleton = .Unsupported(.init(elementType: "Broken", reason: "invalid definition"))
            }
            XCTAssertThrowsError(try wpR1Encoded(invalid)) {
                XCTAssertTrue(String(describing: $0).contains(field))
            }
        }
    }

    func testWPR1NewModifierDefaultsAndPerEdgePaddingFallback() throws {
        let modifiers = try JSONDecoder().decode(SkeletonModifiers.self, from: Data("{}".utf8))
        // All 23 new optional fields stay absent; nil means the documented base behavior.
        XCTAssertEqual(try JSONEncoder().encode(modifiers), Data("{}".utf8))
        XCTAssertNil(modifiers.numericVariant)
        XCTAssertNil(modifiers.interactionStyles)
        XCTAssertNil(modifiers.layoutVariants)
        let partial = try JSONDecoder().decode(SkeletonInsets.self, from: Data(#"{"leading":0,"trailing":13}"#.utf8))
        XCTAssertEqual(partial.resolved(padding: 11), SkeletonInsets(top: 11, leading: 0, bottom: 11, trailing: 13))
        XCTAssertEqual(SkeletonInsets().resolved(), SkeletonInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        XCTAssertNil(SkeletonInteractionStyles().dragStyle(isSource: false, isActive: true))
        let emptyVariant = try JSONDecoder().decode(SkeletonLayoutVariant.self, from: Data("{}".utf8))
        XCTAssertTrue(emptyVariant.matches(try SkeletonLayoutContext()))
        let treeObject = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Fixture("tree")) as? [String: Any])
        var tree = try XCTUnwrap(treeObject["Tree"] as? [String: Any])
        for key in ["modifiers", "rowModifiers", "disclosureModifiers"] { tree.removeValue(forKey: key) }
        let decoded = try JSONDecoder().decode(SkeletonTree.self, from: wpR1JSON(["Tree": tree]))
        XCTAssertNil(decoded.modifiers)
        XCTAssertNil(decoded.rowModifiers)
        XCTAssertNil(decoded.disclosureModifiers)
    }

    func testWPR1AllNamedNegativeModifierFixturesRejectDirectlyAndInElement() throws {
        struct Fixture: Decodable { let name: String; let field: String; let modifiers: ValueType }
        let cases = try JSONDecoder().decode([Fixture].self, from: wpR1Fixture("negative-modifiers"))
        for fixture in cases {
            let data = try JSONEncoder().encode(fixture.modifiers)
            XCTAssertThrowsError(try JSONDecoder().decode(SkeletonModifiers.self, from: data), fixture.name) { error in
                XCTAssertTrue(String(describing: error).contains(fixture.field), "\(fixture.name): \(error)")
            }
            let json: [String: Any] = ["Text": ["text": "Must reject", "modifiers": try JSONSerialization.jsonObject(with: data)]]
            let element = try JSONDecoder().decode(SkeletonElement.self, from: wpR1JSON(json))
            let reasons = wpR1UnsupportedReasons(element)
            XCTAssertTrue(reasons.contains { $0.contains(fixture.field) }, "\(fixture.name) silently accepted")
        }
    }

    func testWPR1NonfiniteNumbersRejectEvenWithPermissiveJSONNumberStrategy() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        for field in ["lineHeightMultiple", "letterSpacing", "itemSpacing", "minHeight", "maxHeight", "minWidth", "flexGrow", "shadowSpread", "textRotationDegrees"] {
            for value in ["Infinity", "-Infinity", "NaN"] {
                XCTAssertThrowsError(try decoder.decode(SkeletonModifiers.self, from: wpR1JSON([field: value])), field) { error in
                    XCTAssertTrue(String(describing: error).contains(field))
                }
            }
        }
        let nested: [(String, [String: Any])] = [
            ("top", ["paddingInsets": ["top": "Infinity"]]),
            ("opacity", ["interactionStyles": ["dragSource": ["opacity": "NaN"]]]),
            ("maxAvailableWidth", ["layoutVariants": [["maxAvailableWidth": "Infinity"]]]),
            ("columns", ["layoutVariants": [["columns": [["type": "fixed", "value": "Infinity"]]]]])
        ]
        for (name, object) in nested {
            XCTAssertThrowsError(try decoder.decode(SkeletonModifiers.self, from: wpR1JSON(object))) { error in
                XCTAssertTrue(String(describing: error).contains(name))
            }
        }
        XCTAssertThrowsError(try SkeletonLayoutContext(availableWidth: .infinity))
        XCTAssertThrowsError(try SkeletonLayoutContext(availableHeight: .nan))
        XCTAssertThrowsError(try SkeletonLayoutContext(availableWidth: -1))
        XCTAssertThrowsError(try SkeletonLayoutContext(availableWidth: 200).narrowed(availableWidth: .nan))
    }

    func testWPR1RequiredTreeAndComponentFieldsCannotDisappear() throws {
        for (fixture, tag, required) in [
            ("tree", "Tree", ["keypath", "idKeypath", "parentIDKeypath", "levelKeypath", "leadingInsetKeypath", "hasChildrenKeypath", "expandedKeypath", "selectedIDStateKeypath", "selectionActionKeypath", "expansionActionKeypath", "rowSkeleton"]),
            // skeleton-spec/1.3, avsnitt 17: variant er valgfri og en åpen verdi (se testen under).
            ("component", "ComponentSurface", ["sourceKeypath", "instanceID"])
        ] {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Fixture(fixture)) as? [String: Any])
            let base = try XCTUnwrap(json[tag] as? [String: Any])
            for field in required {
                for invalid in [nil, NSNull(), 12, " "] as [Any?] {
                    var object = base
                    object[field] = invalid
                    let element = try JSONDecoder().decode(SkeletonElement.self, from: wpR1JSON([tag: object]))
                    guard case .Unsupported(let failure) = element else {
                        XCTFail("\(tag).\(field) silently accepted \(String(describing: invalid))"); continue
                    }
                    XCTAssertTrue(failure.reason?.contains(field) == true, failure.reason ?? "No named error")
                }
            }
        }
    }

    func testSpec13ComponentVariantIsOptionalAndOpen() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Fixture("component")) as? [String: Any])
        let base = try XCTUnwrap(json["ComponentSurface"] as? [String: Any])
        for (raw, expected) in [(nil, SkeletonComponentVariant.inline), (NSNull(), .inline), (12, .inline), (" ", .inline),
                                ("floating", .inline), ("compact", .compact), ("expanded", .expanded), ("pinned", .pinned)] as [(Any?, SkeletonComponentVariant)] {
            var object = base
            object["variant"] = raw
            let element = try JSONDecoder().decode(SkeletonElement.self, from: wpR1JSON(["ComponentSurface": object]))
            guard case .ComponentSurface(let surface) = element else { XCTFail("variant \(String(describing: raw)) made the element invalid"); continue }
            XCTAssertEqual(surface.variant, expected, String(describing: raw))
        }
    }

    func testWPR1TreeRowRequiresVStackAndPreservesNestedDecodeFailures() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wpR1Fixture("tree")) as? [String: Any])
        let base = try XCTUnwrap(json["Tree"] as? [String: Any])
        for row in [["Text": ["text": "wrong"]], ["VStack": 42], ["VStack": ["elements": 42]]] as [[String: Any]] {
            var object = base; object["rowSkeleton"] = row
            let element = try JSONDecoder().decode(SkeletonElement.self, from: wpR1JSON(["Tree": object]))
            guard case .Unsupported = element else { XCTFail("Invalid row accepted"); continue }
        }
        var object = base
        object["rowSkeleton"] = ["VStack": [["Text": ["modifiers": ["numericVariant": "normal"]]]]]
        let element = try JSONDecoder().decode(SkeletonElement.self, from: wpR1JSON(["Tree": object]))
        XCTAssertTrue(wpR1UnsupportedReasons(element).contains { $0.contains("numericVariant") })
    }

    func testWPR1NumericVariantsAndDragSourcePrecedence() throws {
        for value in ["proportional", "tabular"] {
            let data = try wpR1JSON(["numericVariant": value])
            let modifiers = try JSONDecoder().decode(SkeletonModifiers.self, from: data)
            XCTAssertEqual(modifiers.numericVariant?.rawValue, value)
            XCTAssertEqual(try wpR1JSON(JSONSerialization.jsonObject(with: JSONEncoder().encode(modifiers))), data)
        }
        let styles = SkeletonInteractionStyles(dragSource: .init(opacity: 0.42), dragActive: .init(background: "#ffffff", opacity: 0.82))
        XCTAssertNil(styles.dragStyle(isSource: false, isActive: false))
        XCTAssertEqual(styles.dragStyle(isSource: false, isActive: true)?.opacity, 0.82)
        XCTAssertEqual(styles.dragStyle(isSource: true, isActive: true)?.opacity, 0.42)
        XCTAssertEqual(styles.dragStyle(isSource: true, isActive: false)?.opacity, 0.42)
        XCTAssertEqual(styles.dragStyle(isSource: true, isActive: true)?.background, "#ffffff")
    }

    func testWPR1LayoutFirstMatchThresholdsConditionsAndCapabilities() throws {
        var modifiers = SkeletonModifiers()
        modifiers.layoutVariants = [
            SkeletonLayoutVariant(when: SkeletonCondition(scope: .item, keypath: "full", equals: .bool(true)), minAvailableWidth: 500, requiresCapability: [.pointer, .hover], spacing: 8),
            SkeletonLayoutVariant(minAvailableWidth: 500, maxAvailableWidth: 800, spacing: 4),
            SkeletonLayoutVariant(minAvailableWidth: 500, spacing: 2)
        ]
        let rich = try SkeletonLayoutContext(availableWidth: 500, capabilities: [.pointer, .hover])
        for _ in 0..<10 {
            XCTAssertEqual(modifiers.layoutVariant(in: rich, item: .object(["full": .bool(true)]))?.spacing, 8)
        }
        XCTAssertEqual(modifiers.layoutVariant(in: rich, item: .object(["full": .bool(false)]))?.spacing, 4)
        XCTAssertEqual(modifiers.layoutVariant(in: try SkeletonLayoutContext(availableWidth: 800))?.spacing, 4)
        XCTAssertEqual(modifiers.layoutVariant(in: try SkeletonLayoutContext(availableWidth: 801))?.spacing, 2)
        XCTAssertNil(modifiers.layoutVariant(in: try SkeletonLayoutContext(availableWidth: 499)))
        XCTAssertNil(modifiers.layoutVariant(in: try SkeletonLayoutContext()))
        let missingHover = try SkeletonLayoutContext(availableWidth: 500, capabilities: [.pointer])
        XCTAssertEqual(modifiers.layoutVariant(in: missingHover, item: .object(["full": .bool(true)]))?.spacing, 4)
        let height = SkeletonLayoutVariant(minAvailableHeight: 300, maxAvailableHeight: 500)
        XCTAssertTrue(height.matches(try SkeletonLayoutContext(availableHeight: 300)))
        XCTAssertTrue(height.matches(try SkeletonLayoutContext(availableHeight: 500)))
        XCTAssertFalse(height.matches(try SkeletonLayoutContext(availableHeight: 501)))
        XCTAssertFalse(height.matches(try SkeletonLayoutContext()))
    }

    func testWPR1NarrowColumnCannotInheritWholeSurfaceWidth() throws {
        let root = try SkeletonLayoutContext(availableWidth: 1580, availableHeight: 1170, capabilities: [.keyboard, .drag])
        let column = try root.narrowed(availableWidth: 236)
        let widget = try column.narrowed()
        XCTAssertEqual(widget.availableWidth, 236)
        XCTAssertEqual(widget.availableHeight, 1170)
        XCTAssertEqual(widget.capabilities, root.capabilities)
        XCTAssertEqual(try root.narrowed(), root, "No declaration means inheritance, not measurement")
        XCTAssertEqual(try column.narrowed(availableWidth: 1000).availableWidth, 236)
        XCTAssertEqual(try SkeletonLayoutContext().narrowed(availableWidth: 236).availableWidth, 236)
        var modifiers = SkeletonModifiers()
        modifiers.layoutVariants = [SkeletonLayoutVariant(minAvailableWidth: 500, spacing: 8), SkeletonLayoutVariant(maxAvailableWidth: 236, spacing: 2)]
        XCTAssertEqual(modifiers.layoutVariant(in: root)?.spacing, 8)
        XCTAssertEqual(modifiers.layoutVariant(in: widget)?.spacing, 2)
    }

    func testWPR1LegacyPaddingRemainsLossyAndExcludedFieldsAreNotEncoded() throws {
        let modifiers = try JSONDecoder().decode(SkeletonModifiers.self,
            from: Data(#"{"padding":"invalid","clipsToBounds":true,"textTransform":"uppercase","paddingLeadingKeypath":"inset"}"#.utf8))
        XCTAssertNil(modifiers.padding)
        XCTAssertNil(modifiers.contentClip)
        XCTAssertEqual(try JSONEncoder().encode(modifiers), Data("{}".utf8))
    }
}
