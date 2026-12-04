import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import '../config/api_config.dart';
import '../services/api_service.dart';
import '../services/storage_service.dart';
import '../widgets/status_overlay.dart';

class PlayerScreen extends StatefulWidget {
  final String deviceUid;

  const PlayerScreen({super.key, required this.deviceUid});

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver {
  List<LocalContentItem> _playlist = [];
  int _currentIndex = 0;
  int _playIteration = 0; // Incremented on every advance so keys always cycle
  Timer? _slideTimer;
  Timer? _syncTimer;
  Timer? _heartbeatTimer;
  StreamSubscription? _contentsSubscription;

  bool _isLoading = true;
  bool _isSyncing = false;
  bool _syncQueued = false;
  bool _showOverlay = true;
  bool _isOnline = true;
  String _lastSyncTime = '--:--';
  String _deviceStatus = 'Online';

  // Live change alert banner for added / deleted content
  String? _changeNotification;
  bool _isNotificationAdd = true;
  Timer? _notificationDismissTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _enterFullscreen();
    WakelockPlus.enable();
    _loadLocalThenSync();
    _startAutoSync();
    _startRealtimeListener();
    _startHeartbeat();

    Future.delayed(const Duration(seconds: 5), () {
      if (mounted) setState(() => _showOverlay = false);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _slideTimer?.cancel();
    _syncTimer?.cancel();
    _heartbeatTimer?.cancel();
    _contentsSubscription?.cancel();
    _notificationDismissTimer?.cancel();
    WakelockPlus.disable();
    _exitFullscreen();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _enterFullscreen();
      WakelockPlus.enable();
      if (_slideTimer == null && _playlist.isNotEmpty) {
        _startSlideshow();
      }
      _syncNow();
    }
  }

  void _showChangeNotice(String message, {bool isAdd = true}) {
    _notificationDismissTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _changeNotification = message;
      _isNotificationAdd = isAdd;
    });
    _notificationDismissTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _changeNotification = null);
    });
  }

  void _enterFullscreen() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
  }

  void _exitFullscreen() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  Future<void> _loadLocalThenSync() async {
    final local = await StorageService.getLocalPlaylist();
    if (local.isNotEmpty && mounted) {
      setState(() {
        _playlist = local;
        _currentIndex = 0;
        _isLoading = false;
      });
      _startSlideshow();
    }
    await _syncNow();
  }

  void _startRealtimeListener() {
    try {
      _contentsSubscription =
          StbApiService.watchDeviceContents(widget.deviceUid).listen((event) {
        _syncNow();
      }, onError: (err) {
        debugPrint('Realtime contents subscription error: $err');
      });
    } catch (e) {
      debugPrint('Failed to attach realtime content listener: $e');
    }
  }

  void _startAutoSync() {
    _syncTimer = Timer.periodic(ApiConfig.syncInterval, (_) => _syncNow());
  }

  void _startHeartbeat() {
    _sendHeartbeatNow();
    _heartbeatTimer =
        Timer.periodic(ApiConfig.heartbeatInterval, (_) => _sendHeartbeatNow());
  }

  Future<void> _sendHeartbeatNow() async {
    try {
      await StbApiService.sendHeartbeat(widget.deviceUid);
      if (mounted) setState(() => _isOnline = true);
    } catch (_) {
      if (mounted) setState(() => _isOnline = false);
    }
  }

  Future<void> _syncNow() async {
    if (_isSyncing) {
      _syncQueued = true;
      return;
    }
    _isSyncing = true;

    try {
      final remoteContents = await StbApiService.sync(widget.deviceUid);
      final downloaded = await StorageService.syncAndDownload(remoteContents);

      if (!mounted) return;

      final oldLength = _playlist.length;
      final oldIds = _playlist.map((e) => e.id).toSet();
      final newIds = downloaded.map((e) => e.id).toSet();

      final added = downloaded.where((e) => !oldIds.contains(e.id)).toList();
      final deleted = _playlist.where((e) => !newIds.contains(e.id)).toList();

      final currentPlayingItem = _playlist.isNotEmpty && _currentIndex < _playlist.length
          ? _playlist[_currentIndex]
          : null;
      final currentWasDeleted =
          currentPlayingItem != null && !newIds.contains(currentPlayingItem.id);

      final oldKeys = _playlist
          .map((e) => '${e.id}_${e.type}_${e.remoteUrl}_${e.duration}_${e.title}')
          .join(',');
      final newKeys = downloaded
          .map((e) => '${e.id}_${e.type}_${e.remoteUrl}_${e.duration}_${e.title}')
          .join(',');
      final playlistChanged = oldKeys != newKeys;

      if (playlistChanged || _playlist.isEmpty) {
        setState(() {
          _isLoading = false;
          _isOnline = true;
          _deviceStatus = 'Online (${downloaded.length} items)';
          _lastSyncTime = _formatTime(DateTime.now());

          if (downloaded.isNotEmpty) {
            _playlist = downloaded;
            if (currentWasDeleted || _currentIndex >= _playlist.length) {
              _currentIndex = 0;
            } else if (currentPlayingItem != null) {
              final newIdx = _playlist.indexWhere((e) => e.id == currentPlayingItem.id);
              if (newIdx != -1) _currentIndex = newIdx;
            }
          } else if (remoteContents.isEmpty) {
            _playlist = [];
            _currentIndex = 0;
            _cancelSlideTimer();
          }
        });

        final countTransitionedFromSingle = oldLength <= 1 && _playlist.length > 1;
        final countTransitionedToSingle = oldLength > 1 && _playlist.length == 1;

        // Restart slideshow when current slide changed, timer is inactive, or count crossed 1
        if ((currentWasDeleted ||
                countTransitionedFromSingle ||
                countTransitionedToSingle ||
                !(_slideTimer?.isActive ?? false)) &&
            _playlist.isNotEmpty) {
          _cancelSlideTimer();
          _startSlideshow();
        }
      } else {
        if (mounted) {
          setState(() {
            _isOnline = true;
            _lastSyncTime = _formatTime(DateTime.now());
          });
        }
      }

      // Show user-facing feedback banner on TV screen
      if (oldIds.isNotEmpty && added.isNotEmpty) {
        _showChangeNotice(
          added.length == 1
              ? 'New content added: ${added.first.title}'
              : '${added.length} new items added to screen',
          isAdd: true,
        );
      } else if (oldIds.isNotEmpty && deleted.isNotEmpty) {
        _showChangeNotice(
          deleted.length == 1
              ? 'Content removed: ${deleted.first.title}'
              : '${deleted.length} items removed from screen',
          isAdd: false,
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _isOnline = false;
          _deviceStatus = 'Offline (playing cached content)';
        });
      }
    } finally {
      _isSyncing = false;
      if (_syncQueued && mounted) {
        _syncQueued = false;
        unawaited(_syncNow());
      }
    }
  }

  void _cancelSlideTimer() {
    _slideTimer?.cancel();
    _slideTimer = null;
  }

  /// Advances to the next item and restarts the slideshow.
  /// Loops infinitely: Item 0 -> Item 1 -> ... -> Item N -> Item 0
  void _advanceSlide() {
    if (!mounted || _playlist.isEmpty) return;
    _cancelSlideTimer();
    setState(() {
      _playIteration++;
      _currentIndex = (_currentIndex + 1) % _playlist.length;
    });
    _startSlideshow();
  }

  void _startSlideshow() {
    _cancelSlideTimer();
    if (_playlist.isEmpty) return;

    final current = _playlist[_currentIndex];

    if (current.type == 'video') {
      // Safety watchdog timer for video:
      // If video finishes normally, _VideoPlayerWidget calls onFinished() early.
      // But if video decoder hangs or network buffers indefinitely,
      // this watchdog guarantees continuous advancement and endless loop!
      final watchdogSeconds = current.duration > 0 ? current.duration + 5 : 30;
      _slideTimer = Timer(Duration(seconds: watchdogSeconds), () {
        debugPrint('Video watchdog timeout reached for ${current.title}, advancing slide.');
        _advanceSlide();
      });
      return;
    }

    if (current.type == 'web' && _playlist.length == 1) {
      // Keep a single web page live continuously without tearing down and reloading the WebView.
      return;
    }

    final duration = current.duration > 0 ? current.duration : (current.type == 'web' ? 30 : 8);
    _slideTimer = Timer(Duration(seconds: duration), _advanceSlide);
  }

  String _formatTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  void _toggleOverlay() {
    setState(() => _showOverlay = !_showOverlay);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _toggleOverlay,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            _buildContent(),
            if (_showOverlay)
              StatusOverlay(
                deviceUid: widget.deviceUid,
                status: _deviceStatus,
                lastSync: _lastSyncTime,
              ),
            if (_changeNotification != null)
              _buildNotificationBadge(),
          ],
        ),
      ),
    );
  }

  Widget _buildNotificationBadge() {
    return Positioned(
      top: 24,
      right: 24,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 300),
        opacity: _changeNotification != null ? 1.0 : 0.0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: _isNotificationAdd
                ? const Color(0xE6065F46) // Emerald green
                : const Color(0xE692400E), // Amber / orange
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 10,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _isNotificationAdd ? Icons.cloud_done : Icons.delete_sweep,
                color: Colors.white,
                size: 20,
              ),
              const SizedBox(width: 10),
              Text(
                _changeNotification ?? '',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildContent() {
    if (_isLoading && _playlist.isEmpty) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: Color(0xFF6366F1)),
            SizedBox(height: 20),
            Text(
              'Fetching media from Firebase Storage...',
              style: TextStyle(color: Colors.white70, fontSize: 16),
            ),
          ],
        ),
      );
    }

    if (_playlist.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                _isOnline ? Icons.cloud_download_outlined : Icons.wifi_off,
                color: Colors.white38,
                size: 56,
              ),
              const SizedBox(height: 18),
              Text(
                _isOnline
                    ? 'No media files found in Firebase Storage.\n\nPlease upload photos or videos in Firebase Storage to start playback.'
                    : 'Connection unavailable.\nNo cached content found.',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 18,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4F46E5),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () {
                  setState(() => _isLoading = true);
                  _syncNow();
                },
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh Storage'),
              ),
            ],
          ),
        ),
      );
    }

    final item = _playlist[_currentIndex];
    // Dynamic key guarantees widget recreation across slides and loops
    final itemKey = ValueKey('${item.id}_${_currentIndex}_$_playIteration');

    if (item.type == 'web') {
      return _WebPagePlayerWidget(
        key: itemKey,
        url: item.remoteUrl,
        title: item.title,
      );
    }

    if (item.type == 'video') {
      return _VideoPlayerWidget(
        key: itemKey,
        path: item.localPath,
        remoteUrl: item.remoteUrl,
        durationSeconds: item.duration,
        isSingleItem: _playlist.length == 1,
        onFinished: _advanceSlide,
      );
    }

    // Image handling: use local file if present and non-empty, otherwise stream remote URL
    final localFile = File(item.localPath);
    final hasLocalFile = localFile.existsSync() && localFile.lengthSync() > 0;

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 500),
      transitionBuilder: (child, animation) {
        return FadeTransition(opacity: animation, child: child);
      },
      child: hasLocalFile
          ? Image.file(
              localFile,
              key: itemKey,
              fit: BoxFit.contain,
              width: double.infinity,
              height: double.infinity,
              errorBuilder: (context, error, stackTrace) =>
                  _buildImageFallback(item, itemKey),
            )
          : (item.remoteUrl.isNotEmpty
              ? Image.network(
                  item.remoteUrl,
                  key: itemKey,
                  fit: BoxFit.contain,
                  width: double.infinity,
                  height: double.infinity,
                  errorBuilder: (context, error, stackTrace) =>
                      _buildImageFallback(item, itemKey),
                )
              : _buildImageFallback(item, itemKey)),
    );
  }

  Widget _buildImageFallback(LocalContentItem item, Key key) {
    // Schedule clean auto-skip after 2 seconds on decode error
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted && _playlist.isNotEmpty && _playlist[_currentIndex].id == item.id) {
        _advanceSlide();
      }
    });

    return Container(
      key: key,
      color: Colors.black,
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.broken_image_outlined, color: Colors.white38, size: 48),
            const SizedBox(height: 12),
            Text(
              'Loading: ${item.title}',
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}

class _WebPagePlayerWidget extends StatefulWidget {
  final String url;
  final String title;

  const _WebPagePlayerWidget({
    super.key,
    required this.url,
    required this.title,
  });

  @override
  State<_WebPagePlayerWidget> createState() => _WebPagePlayerWidgetState();
}

class _WebPagePlayerWidgetState extends State<_WebPagePlayerWidget> {
  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 13; SmartTV) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  late final WebViewController _controller;
  bool _isLoading = true;
  bool _hasError = false;
  String? _errorDetail;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(_browserUserAgent)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _handleNavigationRequest,
          onPageStarted: (_) {
            _retryTimer?.cancel();
            if (mounted) {
              setState(() {
                _isLoading = true;
                _hasError = false;
                _errorDetail = null;
              });
            }
          },
          onPageFinished: (_) {
            _retryTimer?.cancel();
            if (mounted) {
              setState(() {
                _isLoading = false;
                _hasError = false;
              });
            }
            _triggerEmbeddedMediaPlayback();
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == false) return;
            // Ignore aborted loads caused by client-side redirects or SPA navigation
            if (error.errorCode == -1 ||
                error.description.toUpperCase().contains('ERR_ABORTED') ||
                error.description.toUpperCase().contains('ERR_UNKNOWN_URL_SCHEME')) {
              return;
            }
            if (mounted) {
              setState(() {
                _isLoading = false;
                _hasError = true;
                _errorDetail = error.description;
              });
              _scheduleRetry();
            }
          },
        ),
      );

    if (_controller.platform is AndroidWebViewController) {
      final androidController = _controller.platform as AndroidWebViewController;
      androidController.setMediaPlaybackRequiresUserGesture(false);
      androidController.setOnPlatformPermissionRequest((request) {
        if (request.types.contains(AndroidWebViewPermissionResourceType.protectedMediaId)) {
          request.grant();
        } else {
          request.deny();
        }
      });
    }

    _loadUrl(widget.url);
  }

  @override
  void didUpdateWidget(covariant _WebPagePlayerWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _loadUrl(widget.url);
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  NavigationDecision _handleNavigationRequest(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    final scheme = uri?.scheme.toLowerCase() ?? '';
    if (scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'about' ||
        scheme == 'data' ||
        scheme == 'blob') {
      return NavigationDecision.navigate;
    }
    if (scheme == 'intent') {
      final match = RegExp(r'S\.browser_fallback_url=([^;]+)').firstMatch(request.url);
      if (match != null) {
        final fallback = Uri.decodeComponent(match.group(1)!);
        final fallbackUri = Uri.tryParse(fallback);
        if (fallbackUri != null &&
            (fallbackUri.scheme == 'http' || fallbackUri.scheme == 'https')) {
          _controller.loadRequest(fallbackUri);
        }
      }
    }
    return NavigationDecision.prevent;
  }

  void _loadUrl(String rawUrl) {
    _retryTimer?.cancel();
    final normalized = StbApiService.normalizeWebUrl(rawUrl);
    final uri = Uri.tryParse(normalized);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) {
      if (mounted) {
        setState(() {
          _isLoading = true;
          _hasError = false;
          _errorDetail = null;
        });
      }
      _controller.loadRequest(uri);
    } else if (mounted) {
      setState(() {
        _isLoading = false;
        _hasError = true;
        _errorDetail = 'Invalid URL';
      });
    }
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        _loadUrl(widget.url);
      }
    });
  }

  void _triggerEmbeddedMediaPlayback() {
    const js = '''
      (function() {
        try {
          var media = document.querySelectorAll('video, audio');
          media.forEach(function(el) {
            if (el.paused && !el.ended) {
              var p = el.play();
              if (p && typeof p.catch === 'function') {
                p.catch(function() {
                  el.muted = true;
                  el.play().catch(function() {});
                });
              }
            }
          });
        } catch (e) {}
      })();
    ''';
    _controller.runJavaScript(js).catchError((_) {});
  }

  Widget _buildPlatformWebView() {
    PlatformWebViewWidgetCreationParams params =
        PlatformWebViewWidgetCreationParams(controller: _controller.platform);
    if (_controller.platform is AndroidWebViewController) {
      params = AndroidWebViewWidgetCreationParams
          .fromPlatformWebViewWidgetCreationParams(
        params,
        displayWithHybridComposition: true,
      );
    }
    return WebViewWidget.fromPlatformCreationParams(params: params);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildPlatformWebView(),
        if (_hasError)
          Container(
            color: Colors.black,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.language_rounded, color: Colors.white38, size: 48),
                    const SizedBox(height: 12),
                    Text(
                      widget.title,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white70, fontSize: 16),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      widget.url,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white38, fontSize: 12),
                    ),
                    if (_errorDetail != null && _errorDetail!.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Retrying... ($_errorDetail)',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white38, fontSize: 11),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        if (_isLoading && !_hasError)
          const Center(
            child: CircularProgressIndicator(color: Color(0xFF6366F1)),
          ),
      ],
    );
  }
}

/// Plays a local or streamed video file fullscreen and calls [onFinished] once playback completes.
class _VideoPlayerWidget extends StatefulWidget {
  final String path;
  final String remoteUrl;
  final int durationSeconds;
  final bool isSingleItem;
  final VoidCallback onFinished;

  const _VideoPlayerWidget({
    super.key,
    required this.path,
    required this.remoteUrl,
    required this.durationSeconds,
    this.isSingleItem = false,
    required this.onFinished,
  });

  @override
  State<_VideoPlayerWidget> createState() => _VideoPlayerWidgetState();
}

class _VideoPlayerWidgetState extends State<_VideoPlayerWidget> {
  VideoPlayerController? _controller;
  bool _finished = false;
  Timer? _fallbackTimer;

  @override
  void initState() {
    super.initState();

    // 1. Start initial watchdog timer immediately so decoder/network stalls can NEVER hang
    final initialMaxWait = widget.durationSeconds > 0
        ? widget.durationSeconds + 5
        : 30;
    _fallbackTimer = Timer(Duration(seconds: initialMaxWait), () {
      if (!_finished && mounted && !widget.isSingleItem) {
        debugPrint('Video init watchdog timer expired, advancing.');
        _handleFinish();
      }
    });

    _initVideo();
  }

  Future<void> _initVideo() async {
    try {
      final file = File(widget.path);
      VideoPlayerController controller;

      // Prefer local downloaded file for offline playback
      if (file.existsSync() && file.lengthSync() > 0) {
        controller = VideoPlayerController.file(file);
      } else if (widget.remoteUrl.isNotEmpty) {
        // Stream directly from Firebase Storage if file is still downloading
        controller = VideoPlayerController.networkUrl(Uri.parse(widget.remoteUrl));
      } else {
        _handleFinish();
        return;
      }

      _controller = controller;

      // Set 12s timeout on initialization to prevent infinite wait on network buffer
      await controller.initialize().timeout(const Duration(seconds: 12));
      if (!mounted) {
        controller.dispose();
        return;
      }

      controller.addListener(_checkFinished);

      if (widget.isSingleItem) {
        // Single item in playlist loops seamlessly
        await controller.setLooping(true);
      } else {
        await controller.setLooping(false);
      }

      await controller.setVolume(1.0);
      await controller.play();

      if (mounted) setState(() {});

      // 2. Adjust fallback timer to actual video duration once controller metadata is known
      if (!widget.isSingleItem) {
        _fallbackTimer?.cancel();
        final videoDuration = controller.value.duration;
        final maxWait = videoDuration > Duration.zero
            ? videoDuration + const Duration(seconds: 2)
            : Duration(seconds: widget.durationSeconds > 0 ? widget.durationSeconds : 15);

        _fallbackTimer = Timer(maxWait, () {
          if (!_finished && mounted) {
            _handleFinish();
          }
        });
      }
    } catch (e) {
      debugPrint('Video player initialization error: $e');
      if (mounted) {
        Timer(const Duration(seconds: 2), _handleFinish);
      }
    }
  }

  void _checkFinished() {
    if (_finished || _controller == null || widget.isSingleItem) return;
    final value = _controller!.value;

    // Check 1: Explicit completion flag from ExoPlayer
    if (value.isCompleted) {
      _handleFinish();
      return;
    }

    // Check 2: Player encountered error during streaming/decoding
    if (value.hasError) {
      debugPrint('Video playback error: ${value.errorDescription}');
      _handleFinish();
      return;
    }

    // Check 3: Position reached end or within threshold
    if (value.duration > Duration.zero) {
      final remaining = value.duration - value.position;
      if (value.position >= value.duration || remaining.inMilliseconds < 400) {
        _handleFinish();
        return;
      }
      // Check 4: Some hardware decoders pause on final frame
      if (!value.isPlaying && value.position > Duration.zero && remaining.inMilliseconds < 1500) {
        _handleFinish();
        return;
      }
    }
  }

  void _handleFinish() {
    if (_finished) return;
    _finished = true;
    _fallbackTimer?.cancel();
    widget.onFinished();
  }

  @override
  void dispose() {
    _fallbackTimer?.cancel();
    if (_controller != null) {
      _controller!.removeListener(_checkFinished);
      _controller!.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_controller == null || !_controller!.value.isInitialized) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: Colors.white70),
            SizedBox(height: 16),
            Text('Loading video...', style: TextStyle(color: Colors.white70)),
          ],
        ),
      );
    }

    return Container(
      color: Colors.black,
      child: Center(
        child: AspectRatio(
          aspectRatio: _controller!.value.aspectRatio,
          child: VideoPlayer(_controller!),
        ),
      ),
    );
  }
}