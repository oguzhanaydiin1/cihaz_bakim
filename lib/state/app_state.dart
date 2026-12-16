import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../core/i18n.dart';
import '../core/format.dart';
import '../core/modules.dart';
import '../core/theme.dart' show applyThemeMode;
import '../models/models.dart';
import '../services/cleaner_service.dart';
import '../services/isolate_runner.dart';
import '../services/piti_link.dart';
import '../services/settings_store.dart';
import '../services/updater.dart';

/// Uygulamanın tüm durumu. Ekranlar AppScope.of(context) ile erişir.
class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState(this.service)
      : store = SettingsStore(service.settingsPath, legacyPath: service.legacySettingsPath),
        knownRoots = service.defaultUserFolders().toList(),
        dupeRoots = service.defaultUserFolders().toList(),
        usageRoot = service.defaultUsageRoot();

  final CleanerService service;
  final SettingsStore store;
  AppSettings settings = AppSettings();

  /// Uygulama yönetici izniyle mi çalışıyor? (null = henüz bilinmiyor)
  bool? admin;
  StorageInfo? storage;

  Future<void> init() async {
    settings = await store.load();
    L.apply(language);
    applyThemeMode(settings.theme);
    if (settings.installId.isEmpty) {
      final r = math.Random.secure();
      settings.installId = List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      await store.save(settings);
    }
    if (settings.autoUpdate && Updater.supported) {
      unawaited(checkForUpdates(silent: true));
    }
    final defaults = service.defaultUserFolders();
    knownRoots
      ..clear()
      ..addAll(defaults)
      ..addAll(settings.customRoots.where((r) => !defaults.contains(r)));
    dupeRoots
      ..clear()
      ..addAll(knownRoots);
    notifyListeners();
    storage = await service.storageInfo();
    admin = await service.isAdmin();
    if (service.needsMediaPermission) {
      mediaAccess = await service.mediaAccess();
      WidgetsBinding.instance.addObserver(this);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Android medya izni
  // ---------------------------------------------------------------------------

  /// null = henüz bilinmiyor ya da gerekmiyor (Windows).
  MediaAccess? mediaAccess;

  /// İzin penceresini açar. Kullanıcı daha önce "Bir daha sorma" dediyse Android pencereyi
  /// göstermez; o durumda uygulamanın ayarlar sayfası açılır.
  Future<void> requestMediaAccess() async {
    final before = mediaAccess;
    final after = await service.mediaAccess(request: true);
    mediaAccess = after;
    notifyListeners();
    final unchanged = before != null && before.granted == after.granted && before.location == after.location && before.partial == after.partial;
    if (unchanged && (!after.granted || after.partial || !after.location)) {
      await service.openUrl('package:dev.oalabs.harrier');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refreshMediaAccess());
  }

  /// Ayarlardan dönüldüğünde izin durumunu yeniden okur.
  Future<void> refreshMediaAccess() async {
    if (!service.needsMediaPermission) return;
    mediaAccess = await service.mediaAccess();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Gezinme
  // ---------------------------------------------------------------------------

  ModuleId current = ModuleId.smartScan;

  void open(ModuleId id) {
    current = id;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Süren işlem: ilerleme ve iptal
  // ---------------------------------------------------------------------------

  /// Şu an süren taramanın anlık durumu.
  ScanProgress? progress;
  CancelToken? _token;

  bool get canCancel => _token != null;

  /// Aynı anda yalnızca bir uzun işlem çalışır.
  bool get anyBusy => scanning || junkBusy || dupesBusy || usageBusy || photosBusy || gpsBusy;

  void cancel() => _token?.cancel();

  CancelToken _begin() {
    final t = CancelToken();
    _token = t;
    progress = const ScanProgress();
    return t;
  }

  void _end(CancelToken t) {
    if (identical(_token, t)) {
      _token = null;
      progress = null;
    }
    if (service.needsMediaPermission) unawaited(refreshMediaAccess());
  }

  void _onProgress(ScanProgress p) {
    progress = p;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Akıllı tarama
  // ---------------------------------------------------------------------------

  bool scanning = false;
  double scanStage = 0;
  String scanStep = '';
  DateTime? lastScan;

  void _stage(String text, double stage) {
    scanStep = text;
    scanStage = stage;
    progress = const ScanProgress();
    notifyListeners();
  }

  Future<void> smartScan() async {
    if (anyBusy) return;
    scanning = true;
    final t = _begin();
    final cancelled = L.t('Tarama iptal edildi.', 'Scan cancelled.');
    try {
      _stage(L.t('Depolama bilgisi okunuyor…', 'Reading storage information…'), 0.02);
      storage = await service.storageInfo();

      _stage(L.t('Gereksiz dosyalar taranıyor…', 'Scanning for junk files…'), 0.1);
      final j = await service.scanJunk(onProgress: _onProgress, token: t);
      if (j == null) {
        scanStep = cancelled;
        return;
      }
      junk = j;

      _stage(L.t('Kopya dosyalar aranıyor…', 'Looking for duplicates…'), 0.35);
      final d = await service.findDuplicates(
        dupeRoots,
        minSize: settings.minDuplicateSize,
        excluded: settings.excluded,
        onProgress: _onProgress,
        token: t,
      );
      if (d == null) {
        scanStep = cancelled;
        return;
      }
      dupes = d;

      _stage(L.t('Klasör boyutları hesaplanıyor…', 'Calculating folder sizes…'), 0.7);
      final u = await service.folderUsage(usageRoot, onProgress: _onProgress, token: t);
      if (u == null) {
        scanStep = cancelled;
        return;
      }
      usage = u;

      if (service.supportsStartup) {
        _stage(L.t('Başlangıç programları okunuyor…', 'Reading startup apps…'), 0.95);
        startup = await service.startupItems();
      }

      lastScan = DateTime.now();
      scanStep = '';
      scanStage = 1;
    } catch (e) {
      scanStep = L.t('Tarama sırasında bir hata oluştu: $e', 'Something went wrong during the scan: $e');
    } finally {
      scanning = false;
      _end(t);
      notifyListeners();
    }
  }

  /// Akıllı tarama özetindeki "açılabilir alan".
  int get reclaimableBytes => selectedJunkBytes + selectedDupeBytes;

  int get totalFreed => settings.totalFreed;

  Future<void> _record(String title, int bytes) async {
    if (bytes <= 0) return;
    PitiLink.send('say', text: L.t('Harika, ${formatBytes(bytes)} yer açtın!', 'Nice, you freed ${formatBytes(bytes)}!'), source: 'Harrier');
    settings.totalFreed += bytes;
    settings.history.insert(0, HistoryEntry(date: DateTime.now(), title: title, bytes: bytes));
    if (settings.history.length > 50) settings.history.removeRange(50, settings.history.length);
    await store.save(settings);
  }

  // ---------------------------------------------------------------------------
  // Gereksiz dosyalar
  // ---------------------------------------------------------------------------

  List<JunkCategory>? junk;
  bool junkBusy = false;

  Future<void> scanJunk() async {
    if (anyBusy) return;
    junkBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.scanJunk(onProgress: _onProgress, token: t);
      if (r != null) junk = r;
    } finally {
      junkBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  void toggleJunk(JunkCategory c) {
    if (c.blocked) return;
    c.selected = !c.selected;
    notifyListeners();
  }

  int get selectedJunkBytes =>
      (junk ?? []).where((c) => c.selected && !c.blocked).fold<int>(0, (s, c) => s + c.sizeBytes);

  Future<CleanResult> cleanSelectedJunk() async {
    final selected = (junk ?? []).where((c) => c.selected && !c.blocked).toList();
    junkBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final result = await service.cleanJunk(selected, onProgress: _onProgress);
      await _record(L.t('Gereksiz dosya temizliği', 'Junk file cleanup'), result.freedBytes);
      _end(t);
      _token = _begin(); // yeniden tarama da iptal edilebilsin
      final again = await service.scanJunk(onProgress: _onProgress, token: _token);
      if (again != null) junk = again;
      storage = await service.storageInfo();
      return result;
    } finally {
      junkBusy = false;
      final token = _token;
      if (token != null) _end(token);
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Kopya dosyalar
  // ---------------------------------------------------------------------------

  final List<String> knownRoots;
  final List<String> dupeRoots;
  List<DuplicateGroup>? dupes;
  bool dupesBusy = false;

  bool isCustomRoot(String path) => settings.customRoots.contains(path);

  void toggleRoot(String path) {
    if (dupeRoots.contains(path)) {
      dupeRoots.remove(path);
    } else {
      dupeRoots.add(path);
    }
    notifyListeners();
  }

  Future<void> addRoot(String path) async {
    final p = path.trim();
    if (p.isEmpty) return;
    if (!knownRoots.contains(p)) knownRoots.add(p);
    if (!dupeRoots.contains(p)) dupeRoots.add(p);
    if (!settings.customRoots.contains(p) && !service.defaultUserFolders().contains(p)) {
      settings.customRoots.add(p);
      await store.save(settings);
    }
    notifyListeners();
  }

  Future<void> removeRoot(String path) async {
    knownRoots.remove(path);
    dupeRoots.remove(path);
    settings.customRoots.remove(path);
    await store.save(settings);
    notifyListeners();
  }

  Future<void> scanDuplicates() async {
    if (anyBusy) return;
    dupesBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.findDuplicates(
        dupeRoots,
        minSize: settings.minDuplicateSize,
        excluded: settings.excluded,
        onProgress: _onProgress,
        token: t,
      );
      if (r != null) dupes = r;
    } finally {
      dupesBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  void toggleDuplicate(DuplicateFile f) {
    if (f.keep) return;
    f.selected = !f.selected;
    notifyListeners();
  }

  void keepDuplicate(DuplicateGroup g, DuplicateFile f) {
    g.keepOnly(f);
    notifyListeners();
  }

  int get selectedDupeBytes => (dupes ?? []).fold<int>(0, (s, g) => s + g.selectedBytes);

  /// Seçili kopyaları siler. Silinen dosya sayısını döndürür.
  Future<int> deleteSelectedDuplicates() async {
    final groups = dupes ?? [];
    final paths = [for (final g in groups) ...g.files.where((f) => f.selected).map((f) => f.path)];
    if (paths.isEmpty) return 0;
    final bytes = selectedDupeBytes;
    dupesBusy = true;
    notifyListeners();
    try {
      final deleted = await service.deleteFiles(paths);
      if (deleted > 0) {
        // Kısmen silindiyse yaklaşık değer: silinen oranında.
        await _record(L.t('Kopya dosyalar silindi', 'Duplicates deleted'), (bytes * deleted / paths.length).round());
      }
      for (final g in groups) {
        g.files.removeWhere((f) => f.selected);
      }
      groups.removeWhere((g) => g.files.length < 2);
      storage = await service.storageInfo();
      return deleted;
    } finally {
      dupesBusy = false;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Disk haritası
  // ---------------------------------------------------------------------------

  String usageRoot;
  List<FolderUsage>? usage;
  bool usageBusy = false;

  Future<void> loadUsage([String? root]) async {
    if (anyBusy) return;
    final previous = usageRoot;
    if (root != null) usageRoot = root;
    usageBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.folderUsage(usageRoot, onProgress: _onProgress, token: t);
      if (r != null) {
        usage = r;
      } else {
        usageRoot = previous; // iptal: önceki klasörde kal
      }
    } finally {
      usageBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  String? get usageParent {
    final p = usageRoot.replaceAll(RegExp(r'[\\/]+$'), '');
    final i = p.lastIndexOf(RegExp(r'[\\/]'));
    if (i <= 0) return null;
    final parent = p.substring(0, i);
    // "C:" gibi bir sürücü kökünde kalırsak sonuna ayırıcı ekle.
    return parent.endsWith(':') ? '$parent\\' : parent;
  }

  // ---------------------------------------------------------------------------
  // Başlangıç programları
  // ---------------------------------------------------------------------------

  List<StartupItem>? startup;
  bool startupBusy = false;

  Future<void> loadStartup() async {
    if (startupBusy) return;
    startupBusy = true;
    notifyListeners();
    try {
      startup = await service.startupItems();
    } finally {
      startupBusy = false;
      notifyListeners();
    }
  }

  /// Başarılıysa null, değilse hata mesajı döndürür.
  Future<String?> toggleStartup(StartupItem item) async {
    final target = !item.enabled;
    final error = await service.setStartupEnabled(item, target);
    if (error == null) item.enabled = target;
    notifyListeners();
    return error;
  }

  // ---------------------------------------------------------------------------
  // Uygulama kaldırıcı
  // ---------------------------------------------------------------------------

  List<InstalledApp>? apps;
  bool appsBusy = false;

  /// Şu an kaldırılmakta olan programın anahtarı.
  String? uninstalling;

  Future<void> loadApps() async {
    if (appsBusy) return;
    appsBusy = true;
    notifyListeners();
    try {
      apps = await service.installedApps();
    } finally {
      appsBusy = false;
      notifyListeners();
    }
  }

  Future<UninstallOutcome> uninstall(InstalledApp app) async {
    uninstalling = app.registryKey;
    notifyListeners();
    try {
      final error = await service.runUninstaller(app);
      if (error != null) return UninstallOutcome(removed: false, error: error);
      // Bazı kaldırıcılar işi arka planda bitirir; listeyi biraz bekleyip yenile.
      await Future<void>.delayed(const Duration(seconds: 2));
      final list = await service.installedApps();
      apps = list;
      final removed = !list.any((a) => a.registryKey == app.registryKey);
      String? leftover;
      final loc = app.installLocation;
      if (removed && loc.isNotEmpty && service.isSafeLeftover(loc) && Directory(loc).existsSync()) {
        leftover = loc;
      }
      if (removed) await _record(L.t('Program kaldırıldı: ${app.name}', 'Uninstalled: ${app.name}'), app.sizeBytes);
      return UninstallOutcome(removed: removed, leftoverFolder: leftover);
    } finally {
      uninstalling = null;
      notifyListeners();
    }
  }

  Future<bool> recycleLeftover(String path) => service.recycleFolder(path);

  // ---------------------------------------------------------------------------
  // Pil ve sağlık
  // ---------------------------------------------------------------------------

  BatteryInfo? battery;
  List<DiskHealth>? disks;
  bool healthBusy = false;
  bool healthLoaded = false;

  Future<void> loadHealth() async {
    if (healthBusy) return;
    healthBusy = true;
    notifyListeners();
    try {
      battery = await service.batteryInfo();
      disks = await service.diskHealth();
      healthLoaded = true;
    } finally {
      healthBusy = false;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Medya küçültücü
  // ---------------------------------------------------------------------------

  late String photosRoot = service.defaultPicturesFolder();
  List<PhotoFile>? photos;
  bool photosBusy = false;
  CompressOptions compressOptions = const CompressOptions();

  void setCompressOptions(CompressOptions o) {
    compressOptions = o;
    notifyListeners();
  }

  Future<void> findPhotos([String? root]) async {
    if (anyBusy) return;
    if (root != null) photosRoot = root;
    photosBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.findPhotos(photosRoot, onProgress: _onProgress, token: t);
      if (r != null) photos = r;
    } finally {
      photosBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  void togglePhoto(PhotoFile p) {
    p.selected = !p.selected;
    notifyListeners();
  }

  void selectAllPhotos(bool value) {
    for (final p in photos ?? <PhotoFile>[]) {
      p.selected = value;
    }
    notifyListeners();
  }

  List<PhotoFile> get selectedPhotos => (photos ?? []).where((p) => p.selected).toList();

  Future<CompressResult?> compressSelectedPhotos() async {
    final selected = selectedPhotos;
    if (selected.isEmpty || anyBusy) return null;
    photosBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.compressPhotos(
        [for (final p in selected) p.path],
        compressOptions,
        onProgress: _onProgress,
        token: t,
      );
      if (r != null) {
        final done = r.donePaths.toSet();
        photos?.removeWhere((p) => done.contains(p.path));
        await _record(L.t('Fotoğraflar küçültüldü (${r.compressed} adet)', 'Photos compressed (${r.compressed})'), r.savedBytes);
        storage = await service.storageInfo();
      }
      return r;
    } finally {
      photosBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Konum bilgisi temizleyici
  // ---------------------------------------------------------------------------

  late String gpsRoot = service.defaultPicturesFolder();
  List<GpsPhoto>? gpsPhotos;
  bool gpsBusy = false;

  Future<void> findGpsPhotos([String? root]) async {
    if (anyBusy) return;
    if (root != null) gpsRoot = root;
    gpsBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final r = await service.findLocationPhotos(gpsRoot, onProgress: _onProgress, token: t);
      if (r != null) gpsPhotos = r;
    } finally {
      gpsBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  void toggleGps(GpsPhoto p) {
    p.selected = !p.selected;
    notifyListeners();
  }

  void selectAllGps(bool value) {
    for (final p in gpsPhotos ?? <GpsPhoto>[]) {
      p.selected = value;
    }
    notifyListeners();
  }

  List<GpsPhoto> get selectedGps => (gpsPhotos ?? []).where((p) => p.selected).toList();

  /// (temizlenen, başarısız)
  Future<(int, int)> removeSelectedLocations() async {
    final selected = selectedGps;
    if (selected.isEmpty || anyBusy) return (0, 0);
    gpsBusy = true;
    final t = _begin();
    notifyListeners();
    try {
      final paths = [for (final p in selected) p.path];
      final r = await service.removeLocation(paths, onProgress: _onProgress);
      // Başarılı olanları listeden çıkarmak için yeniden kontrol etmeye gerek yok:
      // seçilenler işlendi; başarısız olanlar bir sonraki taramada yine görünür.
      final done = paths.toSet();
      gpsPhotos?.removeWhere((p) => done.contains(p.path));
      return r;
    } finally {
      gpsBusy = false;
      _end(t);
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Sistem bilgisi
  // ---------------------------------------------------------------------------

  /// Grafiklerde tutulan nokta sayısı (~1,5 sn aralıkla yaklaşık 1,5 dakika).
  static const historyLength = 60;

  SystemInfo? systemInfo;
  LiveStats? live;
  final cpuHistory = <double>[];
  final ramHistory = <double>[];
  final gpuHistory = <double>[];
  StreamSubscription<LiveStats>? _liveSub;
  int _monitorUsers = 0;

  double? get ramPercent {
    final total = systemInfo?.totalRam ?? 0;
    final l = live;
    if (total <= 0 || l == null) return null;
    return ((total - l.ramAvailable) / total * 100).clamp(0.0, 100.0);
  }

  void _push(List<double> list, double v) {
    list.add(v);
    if (list.length > historyLength) list.removeAt(0);
  }

  /// Ekran açıldığında çağrılır; ekran kapanınca [stopSystemMonitor] ile durdurulur.
  Future<void> startSystemMonitor() async {
    _monitorUsers++;
    if (_liveSub != null) return;
    if (systemInfo == null) {
      systemInfo = await service.systemInfo();
      notifyListeners();
    }
    if (_monitorUsers == 0 || _liveSub != null) return; // bu arada ekran kapandıysa başlatma
    _liveSub = service.liveStats().listen(
      (s) {
        live = s;
        // Android işlemci kullanımını göstermez: anlık hızın en yüksek hıza oranı çizilir.
        final maxMhz = systemInfo?.maxMhz ?? 0;
        final cpu = s.cpuPercent ?? (maxMhz > 0 && s.cpuMhz > 0 ? (s.cpuMhz / maxMhz * 100).clamp(0.0, 100.0) : null);
        if (cpu != null) _push(cpuHistory, cpu);
        final ram = ramPercent;
        if (ram != null) _push(ramHistory, ram);
        final gpu = s.gpuPercent;
        if (gpu != null) _push(gpuHistory, gpu);
        notifyListeners();
      },
      onError: (_) {},
    );
  }

  void stopSystemMonitor() {
    if (_monitorUsers > 0) _monitorUsers--;
    if (_monitorUsers == 0) {
      _liveSub?.cancel();
      _liveSub = null;
    }
  }

  // ---------------------------------------------------------------------------
  // Ayarlar
  // ---------------------------------------------------------------------------

  Future<void> setMinDuplicateSize(int bytes) async {
    settings.minDuplicateSize = bytes;
    notifyListeners();
    await store.save(settings);
  }

  Future<void> addExcluded(String path) async {
    final p = path.trim();
    if (p.isEmpty || settings.excluded.contains(p)) return;
    settings.excluded.add(p);
    notifyListeners();
    await store.save(settings);
  }

  Future<void> removeExcluded(String path) async {
    settings.excluded.remove(path);
    notifyListeners();
    await store.save(settings);
  }

  Future<void> clearHistory() async {
    settings.history.clear();
    notifyListeners();
    await store.save(settings);
  }

  /// Başarılı olursa uygulama kapanıp yönetici olarak yeniden açılır.
  Future<bool> relaunchAsAdmin() => service.relaunchAsAdmin();

  AppLanguage get language => switch (settings.language) {
        'tr' => AppLanguage.tr,
        'en' => AppLanguage.en,
        _ => AppLanguage.system,
      };

  Future<void> setLanguage(AppLanguage value) async {
    settings.language = value.name;
    L.apply(value);
    notifyListeners();
    await store.save(settings);
  }

  Future<void> setTheme(String value) async {
    settings.theme = value;
    applyThemeMode(value);
    notifyListeners();
    await store.save(settings);
  }

  Future<void> setSendErrorReports(bool value) async {
    settings.sendErrorReports = value;
    notifyListeners();
    await store.save(settings);
  }

  Future<void> setAutoUpdate(bool value) async {
    settings.autoUpdate = value;
    notifyListeners();
    await store.save(settings);
  }

  // ---------------------------------------------------------------------------
  // Güncelleme
  // ---------------------------------------------------------------------------

  UpdateStatus updateStatus = Updater.supported ? UpdateStatus.latest : UpdateStatus.unsupported;
  UpdateInfo? update;
  double downloadProgress = 0;
  String? updateError;
  DateTime? lastUpdateCheck;

  /// [silent] ise bağlantı hatası ekranda gösterilmez (açılıştaki otomatik denetim).
  Future<void> checkForUpdates({bool silent = false}) async {
    if (!Updater.supported || updateStatus == UpdateStatus.checking || updateStatus == UpdateStatus.downloading) return;
    updateStatus = UpdateStatus.checking;
    updateError = null;
    notifyListeners();
    try {
      update = await Updater.check();
      updateStatus = update == null ? UpdateStatus.latest : UpdateStatus.available;
      lastUpdateCheck = DateTime.now();
    } catch (e) {
      updateStatus = silent ? UpdateStatus.latest : UpdateStatus.error;
      updateError = L.t('Güncelleme sunucusuna ulaşılamadı. İnternet bağlantını kontrol et.',
          'Couldn’t reach the update server. Check your internet connection.');
    }
    notifyListeners();
  }

  /// Yeni sürümü indirir ve kurar. Başarılı olursa uygulama kapanıp yeni sürümle açılır.
  Future<void> installUpdate() async {
    final info = update;
    if (info == null || updateStatus == UpdateStatus.downloading) return;
    updateStatus = UpdateStatus.downloading;
    downloadProgress = 0;
    updateError = null;
    notifyListeners();
    try {
      final path = await Updater.download(info, onProgress: (p) {
        downloadProgress = p;
        notifyListeners();
      });
      updateStatus = UpdateStatus.ready;
      notifyListeners();
      await Updater.install(path);
    } catch (e) {
      updateStatus = UpdateStatus.error;
      updateError = L.t('Güncelleme indirilemedi: $e', 'The update couldn’t be downloaded: $e');
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // İzin kontrolü
  // ---------------------------------------------------------------------------

  PermissionOverview? permissionOverview;
  bool permissionsBusy = false;
  bool permissionsLoaded = false;

  Future<void> loadPermissions() async {
    if (permissionsBusy) return;
    permissionsBusy = true;
    notifyListeners();
    try {
      permissionOverview = await service.permissions();
      permissionsLoaded = true;
    } finally {
      permissionsBusy = false;
      notifyListeners();
    }
  }
}

class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  /// Değişiklikleri dinleyerek erişir (build içinde kullanın).
  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  /// Dinlemeden erişir (olay işleyicilerinde kullanın).
  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
