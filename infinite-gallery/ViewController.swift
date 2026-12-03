//
//  ViewController.swift
//  infinite-gallery
//
//  Created by Fransiscus Bronzedior Driandonny Noryon on 03/09/26.
//

import UIKit

class ViewController: UIViewController {
    
    let headerView: UIView = {
        let view = UIView()
        view.backgroundColor = .wood
        return view
    }()
    
    let titleLabel: UILabel = {
        let label = UILabel()
        label.text = "Scrollery"
        let serif = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title2)
            .withDesign(.serif)?.withSymbolicTraits(.traitBold)
        label.font = serif.map { UIFont(descriptor: $0, size: 22) } ?? .systemFont(ofSize: 22, weight: .bold)
        label.textColor = .gold
        label.textAlignment = .center
        return label
    }()
    
    let dividerLine: UIView = {
        let view = UIView()
        view.backgroundColor = .gold
        return view
    }()
    
    let collectionView: UICollectionView
    var imageIdentifiers: [ImageIdentifier] = []
    let imageLoader: ImageLoader
    var isLoadingMore = false
    var currentScreenSize: CGSize = .zero
    
    let visibleCacheRange = 5
    var lastLoadedRange: ClosedRange<Int>? = nil
    
    var didLoadInitialImages = false
    
    var reconnectToken: NetworkMonitor.SubscriptionToken?
    var circuitRecoveryToken: CircuitBreaker.SubscriptionToken?
    
    init(imageLoader: ImageLoader = ImageLoader()) {
        self.imageLoader = imageLoader
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 12
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        layout.sectionInsetReference = .fromSafeArea
        layout.itemSize = CGSize(width: 1, height: 1)
        
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        view.backgroundColor = .parchment
        
        setupHeader()
        setupCollectionView()
        subscribeToNetworkReconnect()
        subscribeToCircuitBreakerRecovery()
        subscribeToBackgroundRevalidation()
    }
    
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        
        let size = view.bounds.size
        let padding: CGFloat = 32 + view.safeAreaInsets.left + view.safeAreaInsets.right
        let newItemSize = CGSize(width: max(1, size.width - padding), height: max(1, size.height - 200))
        
        if newItemSize != currentScreenSize {
            currentScreenSize = newItemSize
            if let layout = collectionView.collectionViewLayout as? UICollectionViewFlowLayout {
                layout.itemSize = newItemSize
                layout.invalidateLayout()
            }
            let scale = traitCollection.displayScale
            let bytesPerImage = Int(ceil(newItemSize.width * scale) * ceil(newItemSize.height * scale) * 4)
            imageLoader.memoryCache.cache.totalCostLimit = max(50 * 1024 * 1024, bytesPerImage * (2 * visibleCacheRange + 2))

            if !didLoadInitialImages, newItemSize.width > 0, newItemSize.height > 0 {
                didLoadInitialImages = true
                loadInitialImages()
            } else if didLoadInitialImages {
                imageLoader.cancelAllFetches()
                imageLoader.memoryCache.removeAll()
                for index in imageIdentifiers.indices { imageIdentifiers[index].state = .idle }
                lastLoadedRange = nil
                collectionView.reloadData()
                updateImageCache()
            }
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let anchor = visibleItems()?.lowerBound
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self, let anchor, anchor < self.imageIdentifiers.count else { return }
            self.collectionView.scrollToItem(at: IndexPath(item: anchor, section: 0), at: .top, animated: false)
            self.updateImageCache()
        }
    }
    
    func setupHeader() {
        view.addSubview(headerView)
        headerView.addSubview(titleLabel)
        view.addSubview(dividerLine)
        
        [headerView, titleLabel, dividerLine].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
        }
        
        let titleOnSafeArea = titleLabel.topAnchor.constraint(equalTo: headerView.safeAreaLayoutGuide.topAnchor)
        titleOnSafeArea.priority = .defaultHigh

        NSLayoutConstraint.activate([
            titleOnSafeArea,
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: headerView.safeAreaLayoutGuide.topAnchor),
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: headerView.topAnchor, constant: 16),
            headerView.topAnchor.constraint(equalTo: view.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerView.bottomAnchor.constraint(equalTo: dividerLine.topAnchor),
            
            titleLabel.centerXAnchor.constraint(equalTo: headerView.centerXAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: headerView.bottomAnchor, constant: -16),
            
            dividerLine.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dividerLine.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dividerLine.heightAnchor.constraint(equalToConstant: 1)
        ])
    }
    
    func setupCollectionView() {
        collectionView.dataSource = self
        collectionView.prefetchDataSource = self
        collectionView.delegate = self
        collectionView.register(ImageCell.self, forCellWithReuseIdentifier: "ImageCell")
        collectionView.showsVerticalScrollIndicator = false
        collectionView.backgroundColor = .parchment
        
        view.addSubview(collectionView)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: dividerLine.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
    }
    
    func loadInitialImages() {
        GallerySessionStore.shared.load { [weak self] persisted in
            guard let self = self else { return }
            
            if let persisted = persisted, !persisted.isEmpty {
                self.imageIdentifiers = persisted.map { identifier in
                    var identifier = identifier
                    identifier.state = .idle
                    return identifier
                }
                self.collectionView.reloadData()
                self.updateImageCache()
            } else {
                self.imageIdentifiers = (0..<5).map { _ in ImageIdentifier(id: Int.random(in: 1...1_000_000), state: .idle) }
                self.collectionView.reloadData()
                for index in 0..<5 {
                    self.fetchImage(at: index)
                }
            }
        }
    }
    
    func persistSession() {
        GallerySessionStore.shared.save(imageIdentifiers)
    }
    
    func fetchImage(at index: Int) {
        guard index < imageIdentifiers.count else { return }
        guard currentScreenSize.width > 0, currentScreenSize.height > 0 else { return }
        
        let imageID = imageIdentifiers[index].id
        imageIdentifiers[index].state = .loading
        collectionView.reloadItems(at: [IndexPath(item: index, section: 0)])
        
        let key = imageKey(for: index)
        
        imageLoader.loadImage(imageID: imageID, at: index, width: key.width, height: key.height) { [weak self] fetchedIndex, fetchedImageID, image, error in
            guard let self = self, fetchedIndex < self.imageIdentifiers.count else { return }
            guard self.imageIdentifiers[fetchedIndex].id == fetchedImageID else { return }
            guard self.imageKey(for: fetchedIndex) == key else { return }
            if (error as? URLError)?.code == .cancelled { return }
            
            if image != nil {
                self.imageIdentifiers[fetchedIndex].state = .success(imageID: fetchedImageID)
            } else {
                let type = ImageLoadingState.ErrorType.categorize(error)
                self.imageIdentifiers[fetchedIndex].state = .error(type: type, message: type.message)
            }
            
            self.collectionView.reloadItems(at: [IndexPath(item: fetchedIndex, section: 0)])
            self.persistSession()
        }
    }
    
    func loadMoreImages() {
        guard !isLoadingMore else { return }
        isLoadingMore = true

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let indexPaths = (self.imageIdentifiers.count..<self.imageIdentifiers.count + 5).map { IndexPath(item: $0, section: 0) }
            self.collectionView.performBatchUpdates({
                self.imageIdentifiers.append(contentsOf: (0..<5).map { _ in ImageIdentifier(id: Int.random(in: 1...1_000_000), state: .idle) })
                self.collectionView.insertItems(at: indexPaths)
            }) { _ in
                self.persistSession()
                self.updateImageCache()
                self.isLoadingMore = false
            }
        }
    }
    
    func visibleItems() -> ClosedRange<Int>? {
        let items = collectionView.collectionViewLayout.layoutAttributesForElements(in: collectionView.bounds)?
            .map(\.indexPath.item).filter { $0 < imageIdentifiers.count } ?? []
        guard let first = items.min(), let last = items.max() else { return nil }
        return first...last
    }

    func loadRange(around visible: ClosedRange<Int>) -> ClosedRange<Int> {
        max(0, visible.lowerBound - visibleCacheRange)...min(imageIdentifiers.count - 1, visible.upperBound + visibleCacheRange)
    }

    func updateImageCache() {
        guard let visible = visibleItems() else { return }
        let shouldLoadRange = loadRange(around: visible)

        let center = (visible.lowerBound + visible.upperBound) / 2
        for i in shouldLoadRange.sorted(by: { abs($0 - center) < abs($1 - center) }) {
            switch imageIdentifiers[i].state {
            case .idle:
                fetchImage(at: i)
            case .success where imageLoader.memoryCache.get(for: imageKey(for: i)) == nil:
                fetchImage(at: i)
            default:
                break
            }
        }

        if let lastRange = lastLoadedRange {
            for i in lastRange where !shouldLoadRange.contains(i) && i < imageIdentifiers.count {
                imageLoader.cancelFetch(at: i)
                imageLoader.memoryCache.remove(for: imageKey(for: i))
                imageIdentifiers[i].state = .idle
            }
        }
        
        lastLoadedRange = shouldLoadRange
    }
    
    func imageKey(for index: Int) -> ImageRequestKey {
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        return ImageRequestKey(imageID: imageIdentifiers[index].id,
            width: max(1, Int(ceil(currentScreenSize.width * scale))),
            height: max(1, Int(ceil(currentScreenSize.height * scale))))
    }
    
    deinit {
        imageLoader.cancelAllFetches()
        if let token = reconnectToken {
            NetworkMonitor.shared.removeStatusChangeCallback(token)
        }
        if let token = circuitRecoveryToken {
            CircuitBreaker.shared.removeRecoveryCallback(token)
        }
    }
    
    func subscribeToNetworkReconnect() {
        reconnectToken = NetworkMonitor.shared.onStatusChange { [weak self] isConnected in
            guard let self = self, isConnected else { return }
            self.retryFailedImages()
        }
    }

    func subscribeToCircuitBreakerRecovery() {
        circuitRecoveryToken = CircuitBreaker.shared.onRecover { [weak self] in
            self?.retryFailedImages()
        }
    }

    func subscribeToBackgroundRevalidation() {
        imageLoader.onBackgroundRevalidate = { [weak self] index, imageID, _ in
            guard let self = self, index < self.imageIdentifiers.count,
                  self.imageIdentifiers[index].id == imageID else { return }
            self.collectionView.reloadItems(at: [IndexPath(item: index, section: 0)])
        }
    }
    
    func retryFailedImages() {
        guard let visible = visibleItems() else { return }
        for index in loadRange(around: visible) {
            if case .error = imageIdentifiers[index].state {
                imageIdentifiers[index].state = .idle
                fetchImage(at: index)
            }
        }
    }
}

extension ViewController: UICollectionViewDataSource {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return imageIdentifiers.count
    }
    
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "ImageCell", for: indexPath) as! ImageCell
        cell.updateState(imageIdentifiers[indexPath.item].state,
                         image: imageLoader.memoryCache.get(for: imageKey(for: indexPath.item)))
        return cell
    }
}

extension ViewController: UICollectionViewDataSourcePrefetching {
    
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            let index = indexPath.item
            guard index < imageIdentifiers.count else { continue }
            if case .idle = imageIdentifiers[index].state {
                fetchImage(at: index)
            }
        }
    }
    
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            let index = indexPath.item
            guard index < imageIdentifiers.count else { continue }
            imageLoader.cancelFetch(at: index)
            if case .loading = imageIdentifiers[index].state {
                imageIdentifiers[index].state = .idle
            }
        }
    }
}

extension ViewController: UICollectionViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateImageCache()
        
        let offsetY = scrollView.contentOffset.y
        let contentHeight = scrollView.contentSize.height
        let screenHeight = scrollView.frame.height
        
        if offsetY + screenHeight >= contentHeight - screenHeight {
            loadMoreImages()
        }
    }
}

//#Preview {
//    ViewController()
//}
