import CoreLocation
import MapLibre
import SwiftUI

struct TripMapView: View {
    let trip: Trip?
    @State private var showing = false
    @Environment(DriveStore.self) private var store
    @State private var points: [TrackPoint] = []
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let trip {
                if trip.id != nil || store.isDemo {
                    recordedMap
                } else {
                    Text("Update the history add-on for trip maps.")
                        .font(.subheadline).foregroundStyle(Color.detailText)
                }
            } else {
                Button {
                    showing = true
                } label: {
                    HStack {
                        Label("Vehicle location", systemImage: "map")
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                    .font(.body.weight(.medium))
                    .frame(minHeight: 46).contentShape(.rect)
                }
                .accessibilityHint("Loads the recorded position only while the map is open.")
            }
        }
        .sheet(isPresented: $showing) {
            NavigationStack {
                Group {
                    if trip == nil { recordedMap }
                    else { MapCanvas(points: points) }
                }
                .navigationTitle(store.isDemo ? "Demo map" : trip == nil ? "Last recorded position" : "Trip map")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showing = false }
                    }
                }
            }
            .privacySensitive()
            .coveredWhenInactive()
        }
    }

    private var recordedMap: some View {
        Group {
            if !points.isEmpty {
                MapCanvas(points: points, expand: trip == nil ? nil : { showing = true })
            } else if let error {
                VStack(spacing: 8) {
                    Text(error).font(.subheadline).foregroundStyle(Color.detailText)
                    Button("Try again") { retry += 1 }.frame(minHeight: 44)
                }
                .multilineTextAlignment(.center).padding()
            } else {
                ProgressView("Loading map").frame(minHeight: 220)
            }
        }
        .frame(maxWidth: .infinity)
        .privacySensitive()
        .task(id: retry) { if points.isEmpty { await load() } }
        .onDisappear {
            if trip == nil || !showing {
                points = []
                error = nil
            }
        }
    }

    private func load() async {
        error = nil
        do {
            let result: [TrackPoint]
            if store.isDemo {
                // Fictional route through a public park, separate from all server activity.
                let path = [(37.7696, -122.4547), (37.7725, -122.4590), (37.7730, -122.4647),
                            (37.7715, -122.4703), (37.7706, -122.4778), (37.7705, -122.4844),
                            (37.7690, -122.4891), (37.7683, -122.4942), (37.7685, -122.5049)]
                result = (trip == nil ? Array(path.suffix(1)) : path).map { TrackPoint(latitude: $0.0, longitude: $0.1) }
            } else if let session = store.connection {
                let reader = try Reader(address: session.host, source: session.source)
                if let trip {
                    guard let id = trip.id else { throw ReadFailure.unsupported }
                    result = try await reader.route(tripID: id, token: session.validToken)
                } else {
                    result = try await reader.lastPosition(token: session.validToken).map { [$0] } ?? []
                }
            } else { throw ReadFailure.signIn }
            guard !Task.isCancelled else { return }
            if result.count < (trip == nil ? 1 : 2) {
                error = "TeslaMate has no usable location data for this view."
            } else {
                points = result
            }
        } catch ReadFailure.signIn {
            error = "Refresh the dashboard to sign in again."
        } catch {
            if !Task.isCancelled {
                self.error = "Couldn’t load the recorded location. Check your connection and try again."
            }
        }
    }
}

private struct MapCanvas: View {
    let points: [TrackPoint]
    var expand: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    @State private var mapFailed = false
    @State private var mapID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            if mapFailed {
                VStack {
                    Label("Couldn’t load the map tiles.", systemImage: "wifi.slash")
                    Button("Retry") { resetMap() }.frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: 220, maxHeight: expand == nil ? .infinity : nil)
            } else if let expand {
                Button(action: expand) {
                    map.allowsHitTesting(false)
                        .frame(height: 220)
                        .clipShape(.rect(cornerRadius: 12))
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.body.weight(.medium)).foregroundStyle(.primary)
                                .padding(10).background(.regularMaterial, in: .circle).padding(10)
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Expand trip map")
                .accessibilityIdentifier("trip-map-preview")
            } else {
                map
            }
            HStack {
                Text("[OpenFreeMap](https://openfreemap.org) · [© OpenMapTiles](https://openmaptiles.org) · [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright)")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if expand == nil {
                    Button("Recenter", systemImage: "scope") { resetMap() }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .padding(.horizontal, expand == nil ? 16 : 0)
            .padding(.vertical, 4)
        }
        .onChange(of: scheme) { resetMap() }
    }

    private var map: some View {
        VectorMap(points: points, dark: scheme == .dark, preview: expand != nil) { mapFailed = true }
            .id(mapID)
            .accessibilityIdentifier("recorded-map")
    }

    private func resetMap() {
        mapFailed = false
        mapID = UUID()
    }
}

private struct VectorMap: UIViewRepresentable {
    let points: [TrackPoint]
    let dark: Bool
    let preview: Bool
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        let style = dark ? "dark" : "liberty"
        let map = MLNMapView(frame: .zero, styleURL: URL(string: "https://tiles.openfreemap.org/styles/" + style))
        map.delegate = context.coordinator
        map.maximumZoomLevel = 18
        map.showsUserLocation = false
        map.showsScale = !preview
        map.tintColor = (UIColor(named: "AccentColor") ?? .systemTeal)
        return map
    }

    func updateUIView(_ view: MLNMapView, context: Context) {}

    static func dismantleUIView(_ view: MLNMapView, coordinator: Coordinator) {
        view.delegate = nil
        if let annotations = view.annotations { view.removeAnnotations(annotations) }
    }

    @MainActor final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        let owner: VectorMap

        init(_ owner: VectorMap) { self.owner = owner }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            let line = owner.points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            guard let first = line.first, let last = line.last else { return }
            if line.count > 1 {
                let route = MLNPolyline(coordinates: line, count: UInt(line.count))
                mapView.addAnnotation(route)
                pin(first, title: "Start", on: mapView)
                pin(last, title: "Finish", on: mapView)
                let padding = owner.preview ? UIEdgeInsets(top: 62, left: 32, bottom: 32, right: 42)
                                            : UIEdgeInsets(top: 90, left: 46, bottom: 76, right: 46)
                mapView.setVisibleCoordinates(line, count: UInt(line.count), edgePadding: padding, animated: false)
            } else {
                pin(first, title: "Vehicle", on: mapView)
                mapView.setCenter(first, zoomLevel: 15, animated: false)
            }
        }

        private func pin(_ point: CLLocationCoordinate2D, title: String, on view: MLNMapView) {
            let marker = MLNPointAnnotation()
            marker.coordinate = point
            marker.title = title
            view.addAnnotation(marker)
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            guard let marker = annotation as? MLNPointAnnotation else { return nil }
            let pin = MLNAnnotationView(reuseIdentifier: "recorded-point")
            pin.frame = CGRect(x: 0, y: 0, width: 34, height: 34)
            pin.backgroundColor = marker.title == "Start" ? .systemBackground : (UIColor(named: "AccentColor") ?? .systemTeal)
            pin.layer.cornerRadius = 17
            pin.layer.borderColor = (UIColor(named: "AccentColor") ?? .systemTeal).cgColor
            pin.layer.borderWidth = 2
            let symbol = marker.title == "Vehicle" ? "car.fill" : marker.title == "Finish" ? "flag.checkered" : "circle.fill"
            let icon = UIImageView(image: UIImage(systemName: symbol))
            icon.tintColor = marker.title == "Start" ? (UIColor(named: "AccentColor") ?? .systemTeal) : .systemBackground
            icon.frame = pin.bounds.insetBy(dx: 7, dy: 7)
            icon.contentMode = .scaleAspectFit
            pin.addSubview(icon)
            pin.isAccessibilityElement = true
            pin.accessibilityLabel = marker.title
            return pin
        }

        func mapView(_ mapView: MLNMapView, strokeColorForShapeAnnotation annotation: MLNShape) -> UIColor {
            (UIColor(named: "AccentColor") ?? .systemTeal)
        }

        func mapView(_ mapView: MLNMapView, lineWidthForPolylineAnnotation annotation: MLNPolyline) -> CGFloat { 5 }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            owner.onFailure()
        }
    }
}
