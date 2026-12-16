import 'dart:async';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:app_lares/polar_h10/polar_h10_models.dart';
import 'package:app_lares/services/acquisition_event_log.dart';
import 'package:app_lares/wearable_agm_packet_parser.dart';
import 'package:share_plus/share_plus.dart';

import 'acquisition_csv_file.dart';

class UnifiedAcquisitionCsvLogger {
  UnifiedAcquisitionCsvLogger({this.eventLog});

  static final RegExp _counterPattern = RegExp(r'^\d+$');
  static const List<_CsvSensorField> _sensorFields = [
    _CsvSensorField(prefix: 'CO2', label: 'CO2', unit: 'ppm'),
    _CsvSensorField(prefix: 'TEM1', label: 'Internal Temperature', unit: '°C'),
    _CsvSensorField(prefix: 'HUM1', label: 'Internal Humidity', unit: '%'),
    _CsvSensorField(prefix: 'VOC', label: 'VOC'),
    _CsvSensorField(prefix: 'NOX', label: 'NOX'),
    _CsvSensorField(prefix: 'VOCi', label: 'VOC Index'),
    _CsvSensorField(prefix: 'NOXi', label: 'NOX Index'),
    _CsvSensorField(prefix: 'NH3', label: 'NH3', unit: 'ppm'),
    _CsvSensorField(prefix: 'CO', label: 'CO', unit: 'ppm'),
    _CsvSensorField(prefix: 'Batt', label: 'Battery Level', unit: '%'),
    _CsvSensorField(prefix: 'NO2', label: 'NO2', unit: 'ppb'),
    _CsvSensorField(prefix: 'PM1.0', label: 'PM1.0', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'PM2.5', label: 'PM2.5', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'PM10', label: 'PM10', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'TEM2', label: 'External Temperature', unit: '°C'),
    _CsvSensorField(prefix: 'HUM2', label: 'External Humidity', unit: '%'),
    _CsvSensorField(prefix: 'PRE', label: 'Atmospheric Pressure', unit: 'Pa'),
  ];

  static final Map<String, _CsvSensorField> _sensorFieldsByPrefix = {
    for (final field in _sensorFields) field.prefix: field,
  };

  static const List<_CsvSensorField> _environmentalV2SensorFields = [
    _CsvSensorField(prefix: 'PM1', label: 'PM1.0', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'PM2.5', label: 'PM2.5', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'PM10', label: 'PM10', unit: 'ug/m3'),
    _CsvSensorField(prefix: 'VOCi', label: 'VOC Index'),
    _CsvSensorField(prefix: 'NOXi', label: 'NOX Index'),
    _CsvSensorField(
      prefix: 'Temp',
      label: 'Temperature',
      unit: '\u00B0C',
    ),
    _CsvSensorField(prefix: 'Hum', label: 'Humidity', unit: '%'),
    _CsvSensorField(prefix: 'CO2', label: 'CO2', unit: 'ppm'),
    _CsvSensorField(prefix: 'Date', label: 'Date'),
    _CsvSensorField(prefix: 'Time', label: 'Time'),
    _CsvSensorField(prefix: 'Lat', label: 'Lat', unit: '\u00B0'),
    _CsvSensorField(prefix: 'Long', label: 'Long', unit: '\u00B0'),
    _CsvSensorField(prefix: 'Accx', label: 'acc_x', unit: 'g'),
    _CsvSensorField(prefix: 'Accy', label: 'acc_y', unit: 'g'),
    _CsvSensorField(prefix: 'Accz', label: 'acc_z', unit: 'g'),
    _CsvSensorField(prefix: 'Act', label: 'step_activity'),
  ];

  static final Map<String, _CsvSensorField>
      _environmentalV2SensorFieldsByType = {
    for (final field in _environmentalV2SensorFields) field.prefix: field,
  };

  File? _file;
  IOSink? _sink;
  AcquisitionCsvFile? _output;
  Future<void>? _startFuture;
  String? _fileName;
  bool _isStarted = false;
  bool _isStopped = false;
  Future<void> _writeQueue = Future<void>.value();
  Future<void>? _stopFuture;
  final Map<String, _EnvironmentalClusterState> _environmentalClusters = {};
  final Map<String, _EnvironmentalV2ClusterState> _environmentalV2Clusters =
      {};

  /// Companion log of the connection events (Acquisition_events_*.csv),
  /// created, closed and exported together with the data file.
  final AcquisitionEventLog? eventLog;

  String? get fileName => _fileName;

  File? get file => _file;

  bool get isStarted => _isStarted;

  bool get isStopped => _isStopped;

  /// Opens the data file. [existingFilePath] (Android): acquisition recovered
  /// after the app process was restarted, the rows go on in the same file.
  /// Calls while a start is in progress or done share it; after [stop] a new
  /// start creates a new file (initialization failed and started again from
  /// the same scan page).
  Future<void> start({
    String? existingFilePath,
    String? existingFileName,
    DateTime? startedAt,
    String? sessionId,
  }) {
    final pending = _startFuture;
    if (pending != null) return pending;
    final operation = _start(
      existingFilePath: existingFilePath,
      existingFileName: existingFileName,
      startedAt: startedAt,
      sessionId: sessionId,
    );
    _startFuture = operation;
    return operation.catchError((Object error, StackTrace stackTrace) {
      _startFuture = null;
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  Future<void> _start({
    String? existingFilePath,
    String? existingFileName,
    DateTime? startedAt,
    String? sessionId,
  }) async {
    // Before, start() did nothing the second time and the new attempt wrote
    // no data.
    if (_isStarted && !_isStopped) {
      return;
    }
    final previousStop = _stopFuture;
    if (previousStop != null) {
      await previousStop;
    }

    final now = Platform.isAndroid ? startedAt ?? DateTime.now() : DateTime.now();
    _fileName = Platform.isAndroid && existingFilePath != null
        ? existingFileName ?? File(existingFilePath).uri.pathSegments.last
        : 'Acquisition_data_${_formatFileTimestamp(now)}.csv';
    final output = await AcquisitionCsvFile.open(
      fileName: _fileName!,
      existingFilePath: Platform.isAndroid ? existingFilePath : null,
      sessionId: sessionId,
    );

    _output = output;
    _file = output.file;
    _sink = output.sink;
    _isStarted = true;
    _isStopped = false;
    _stopFuture = null;
    _environmentalClusters.clear();
    _environmentalV2Clusters.clear();

    // Event log next to the data file. After a recovery it goes on in the
    // same file (the events before the restart are kept).
    final eventLog = this.eventLog;
    if (eventLog != null) {
      try {
        await eventLog.open(
          File(
            '${output.file.parent.path}${Platform.pathSeparator}'
            '${AcquisitionEventLog.fileNameFor(_fileName!)}',
          ),
          append: Platform.isAndroid && existingFilePath != null,
        );
      } catch (_) {
        // The event log must never block the acquisition.
      }
    }
  }

  Future<void> appendEnvironmentalMessage({
    required DateTime receivedAt,
    String? deviceId,
    required String deviceName,
    required String gpsCoordinates,
    required String value,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null) {
        return;
      }

      final trimmedValue = value.trim();
      if (_isCounterMessage(trimmedValue)) {
        final counter = int.parse(trimmedValue);
        if (counter >= 1) {
          _handleCounter(
            counter,
            receivedAt,
            Platform.isAndroid ? deviceId ?? deviceName : deviceName,
            deviceName,
            gpsCoordinates,
            sink,
          );
          await _output!.flush();
        }
        return;
      }

      _handleDataMessage(
        Platform.isAndroid ? deviceId ?? deviceName : deviceName,
        trimmedValue,
      );
    });
  }

  Future<void> appendEnvironmentalV2Message({
    required DateTime receivedAt,
    required String deviceId,
    required String deviceName,
    required String gpsCoordinates,
    required String messageType,
    required String value,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null) {
        return;
      }

      if (!_environmentalV2SensorFieldsByType.containsKey(messageType)) {
        return;
      }

      final cluster = _environmentalV2Clusters.putIfAbsent(
        deviceId,
        _EnvironmentalV2ClusterState.new,
      );
      final closesCurrentRow = cluster.delimiterType == messageType;
      if (closesCurrentRow) {
        _flushEnvironmentalV2ClusterIfNeeded(cluster, sink);
      }

      if (cluster.delimiterType == null) {
        cluster
          ..delimiterType = messageType
          ..receivedAt = receivedAt
          ..deviceName = deviceName
          ..gpsCoordinates = gpsCoordinates;
      }
      cluster.values[messageType] = value;

      if (closesCurrentRow) {
        await _output!.flush();
      }
    });
  }

  Future<void> appendWearableAgmBatch({
    required DateTime receivedAt,
    required String deviceName,
    required String gpsCoordinates,
    required List<WearableAgmSample> samples,
    List<DateTime>? phoneTimes,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null || samples.isEmpty) {
        return;
      }

      sink.writeln(
        [
          _escapeCsvField(_formatWearableTimestamp(receivedAt)),
          _escapeCsvField(deviceName),
          _escapeCsvField(_formatWearableDataReceived(samples, phoneTimes)),
          _escapeCsvField(gpsCoordinates),
        ].join(';'),
      );
      await _output!.flush();
    });
  }

  Future<void> appendPolarHrSample({
    required DateTime receivedAt,
    required String deviceName,
    required String gpsCoordinates,
    required int hrBpm,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null) {
        return;
      }

      sink.writeln(
        [
          _escapeCsvField(_formatWearableTimestamp(receivedAt)),
          _escapeCsvField(_polarDeviceName(deviceName)),
          _escapeCsvField('HR=$hrBpm'),
          _escapeCsvField(gpsCoordinates),
        ].join(';'),
      );
      await _output!.flush();
    });
  }

  Future<void> appendPolarEcgSamples({
    required String deviceName,
    required List<String> gpsCoordinatesBySample,
    required List<PolarH10EcgSample> samples,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null || samples.isEmpty) {
        return;
      }

      for (var index = 0; index < samples.length; index += 1) {
        final sample = samples[index];
        final gpsCoordinates = index < gpsCoordinatesBySample.length
            ? gpsCoordinatesBySample[index]
            : 'NA';
        sink.writeln(
          [
            _escapeCsvField(_formatWearableTimestamp(sample.sampleTimestamp)),
            _escapeCsvField(_polarDeviceName(deviceName)),
            _escapeCsvField('ECG_raw=${sample.ecgMicrovolts}'),
            _escapeCsvField(gpsCoordinates),
          ].join(';'),
        );
      }
      await _output!.flush();
    });
  }

  Future<void> appendPolarAccelerometerSamples({
    required String deviceName,
    required List<String> gpsCoordinatesBySample,
    required List<PolarH10AccelerometerSample> samples,
  }) {
    return _enqueue(() async {
      final sink = _sink;
      if (!_isStarted || _isStopped || sink == null || samples.isEmpty) {
        return;
      }

      for (var index = 0; index < samples.length; index += 1) {
        final sample = samples[index];
        final gpsCoordinates = index < gpsCoordinatesBySample.length
            ? gpsCoordinatesBySample[index]
            : 'NA';
        sink.writeln(
          [
            _escapeCsvField(_formatWearableTimestamp(sample.sampleTimestamp)),
            _escapeCsvField(_polarDeviceName(deviceName)),
            _escapeCsvField(
              'ACC_x=${sample.xMilliG},'
              'ACC_y=${sample.yMilliG},'
              'ACC_z=${sample.zMilliG}',
            ),
            _escapeCsvField(gpsCoordinates),
          ].join(';'),
        );
      }
      await _output!.flush();
    });
  }

  Future<void> stop() {
    final existingStop = _stopFuture;
    if (existingStop != null) {
      return existingStop;
    }
    if (_isStopped) {
      return Future<void>.value();
    }

    // The next start() opens a new file.
    _startFuture = null;
    final stopFuture = _enqueue(() async {
      final sink = _sink;
      if (sink != null) {
        for (final cluster in _environmentalClusters.values) {
          _flushEnvironmentalClusterIfNeeded(cluster, sink);
        }
        for (final cluster in _environmentalV2Clusters.values) {
          _flushEnvironmentalV2ClusterIfNeeded(cluster, sink);
        }
      }
      _environmentalClusters.clear();
      _environmentalV2Clusters.clear();
      _isStopped = true;
      _sink = null;

      if (sink != null) {
        await _output!.close();
        _output = null;
      }
      try {
        await eventLog?.close();
      } catch (_) {}
    });
    _stopFuture = stopFuture;
    return stopFuture;
  }

  Future<void> exportToDownloadsOrShare({Rect? sharePositionOrigin}) async {
    await stop();

    final file = _file;
    final fileName = _fileName;
    if (file == null || fileName == null || !await file.exists()) {
      throw const UnifiedAcquisitionCsvLoggerException(
        'CSV file is not available.',
      );
    }

    // The event log goes with the data.
    final eventsFile = eventLog?.file;
    final File? exportedEventsFile =
        eventsFile != null && await eventsFile.exists() ? eventsFile : null;
    final eventsFileName = AcquisitionEventLog.fileNameFor(fileName);

    if (Platform.isAndroid && await _copyToAndroidDownloads(file, fileName)) {
      if (exportedEventsFile != null) {
        await _copyToAndroidDownloads(exportedEventsFile, eventsFileName);
      }
      return;
    }

    await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile(file.path, mimeType: 'text/csv', name: fileName),
          if (exportedEventsFile != null)
            XFile(
              exportedEventsFile.path,
              mimeType: 'text/csv',
              name: eventsFileName,
            ),
        ],
        subject: fileName,
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _writeQueue.catchError((_) {}).then((_) => action());
    _writeQueue = next.catchError((_) {});
    return next;
  }

  Future<bool> _copyToAndroidDownloads(File source, String fileName) async {
    final downloadsDirectory = Directory('/storage/emulated/0/Download');
    try {
      if (!await downloadsDirectory.exists()) {
        return false;
      }

      final destination = File(
        '${downloadsDirectory.path}${Platform.pathSeparator}$fileName',
      );
      await source.copy(destination.path);
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _isCounterMessage(String value) {
    return _counterPattern.hasMatch(value);
  }

  void _handleCounter(
    int counter,
    DateTime receivedAt,
    String deviceId,
    String deviceName,
    String gpsCoordinates,
    IOSink sink,
  ) {
    final cluster = _environmentalClusters.putIfAbsent(
      deviceId,
      _EnvironmentalClusterState.new,
    );
    _flushEnvironmentalClusterIfNeeded(cluster, sink);
    cluster
      ..counter = counter
      ..receivedAt = receivedAt
      ..deviceName = deviceName
      ..gpsCoordinates = gpsCoordinates
      ..values.clear();
  }

  void _handleDataMessage(String deviceName, String message) {
    final cluster = _environmentalClusters[deviceName];
    if (cluster == null || cluster.counter == null) {
      return;
    }

    final separatorIndex = message.indexOf(':');
    if (separatorIndex <= 0) {
      return;
    }

    final prefix = message.substring(0, separatorIndex);
    if (!_sensorFieldsByPrefix.containsKey(prefix)) {
      return;
    }

    cluster.values[prefix] = message.substring(separatorIndex + 1).trim();
  }

  void _flushEnvironmentalClusterIfNeeded(
    _EnvironmentalClusterState cluster,
    IOSink sink,
  ) {
    if (cluster.counter == null ||
        cluster.receivedAt == null ||
        cluster.deviceName == null ||
        cluster.gpsCoordinates == null) {
      return;
    }

    sink.writeln(_buildEnvironmentalClusterRow(cluster));
    cluster.clear();
  }

  String _buildEnvironmentalClusterRow(_EnvironmentalClusterState cluster) {
    return [
      _escapeCsvField(_formatEnvironmentalTimestamp(cluster.receivedAt!)),
      _escapeCsvField(cluster.deviceName!),
      _escapeCsvField(_buildEnvironmentalDataReceivedString(cluster)),
      _escapeCsvField(cluster.gpsCoordinates!),
    ].join(';');
  }

  String _buildEnvironmentalDataReceivedString(
    _EnvironmentalClusterState cluster,
  ) {
    return _sensorFields.map((field) {
      final value = cluster.values[field.prefix] ?? 'NA';
      return field.formatValue(value);
    }).join(',');
  }

  void _flushEnvironmentalV2ClusterIfNeeded(
    _EnvironmentalV2ClusterState cluster,
    IOSink sink,
  ) {
    if (cluster.delimiterType == null ||
        cluster.receivedAt == null ||
        cluster.deviceName == null ||
        cluster.gpsCoordinates == null) {
      return;
    }

    sink.writeln(
      [
        _escapeCsvField(_formatEnvironmentalTimestamp(cluster.receivedAt!)),
        _escapeCsvField(cluster.deviceName!),
        _escapeCsvField(_buildEnvironmentalV2DataReceivedString(cluster)),
        _escapeCsvField(cluster.gpsCoordinates!),
      ].join(';'),
    );
    cluster.clear();
  }

  String _buildEnvironmentalV2DataReceivedString(
    _EnvironmentalV2ClusterState cluster,
  ) {
    return _environmentalV2SensorFields.map((field) {
      final value = cluster.values[field.prefix] ?? 'NA';
      return field.formatValue(value);
    }).join(',');
  }

  /// Samples of one notification; with [phoneTimes] (time alignment) every
  /// sample also gets tp = its phone time, in the format of the TIMESTAMP
  /// column.
  String _formatWearableDataReceived(
    List<WearableAgmSample> samples,
    List<DateTime>? phoneTimes,
  ) {
    final times =
        phoneTimes != null && phoneTimes.length == samples.length
            ? phoneTimes
            : null;
    return [
      for (var index = 0; index < samples.length; index++)
        formatWearableSampleForCsv(
          samples[index],
          phoneTime:
              times == null ? null : _formatWearableTimestamp(times[index]),
        ),
    ].join(' - ');
  }

  String _polarDeviceName(String deviceName) {
    final trimmedName = deviceName.trim();
    return trimmedName.isEmpty ? 'POLAR_H10' : trimmedName;
  }

  String _escapeCsvField(String value) {
    final needsEscaping = value.contains(';') ||
        value.contains('"') ||
        value.contains('\n') ||
        value.contains('\r');

    if (!needsEscaping) {
      return value;
    }

    return '"${value.replaceAll('"', '""')}"';
  }

  String _formatEnvironmentalTimestamp(DateTime value) {
    return value.toLocal().toIso8601String();
  }

  String _formatWearableTimestamp(DateTime value) {
    final local = value.toLocal();
    final date = [
      local.year.toString().padLeft(4, '0'),
      local.month.toString().padLeft(2, '0'),
      local.day.toString().padLeft(2, '0'),
    ].join('-');
    final time = [
      local.hour.toString().padLeft(2, '0'),
      local.minute.toString().padLeft(2, '0'),
      local.second.toString().padLeft(2, '0'),
    ].join(':');
    final millisecond = local.millisecond.toString().padLeft(3, '0');

    return '${date}T$time,$millisecond';
  }

  String _formatFileTimestamp(DateTime value) {
    final local = value.toLocal();
    final date = [
      local.year.toString().padLeft(4, '0'),
      local.month.toString().padLeft(2, '0'),
      local.day.toString().padLeft(2, '0'),
    ].join('-');
    final time = [
      local.hour.toString().padLeft(2, '0'),
      local.minute.toString().padLeft(2, '0'),
      local.second.toString().padLeft(2, '0'),
    ].join('-');

    return '${date}_$time';
  }
}

class _EnvironmentalClusterState {
  int? counter;
  DateTime? receivedAt;
  String? deviceName;
  String? gpsCoordinates;
  final Map<String, String> values = {};

  void clear() {
    counter = null;
    receivedAt = null;
    deviceName = null;
    gpsCoordinates = null;
    values.clear();
  }
}

class _EnvironmentalV2ClusterState {
  String? delimiterType;
  DateTime? receivedAt;
  String? deviceName;
  String? gpsCoordinates;
  final Map<String, String> values = {};

  void clear() {
    delimiterType = null;
    receivedAt = null;
    deviceName = null;
    gpsCoordinates = null;
    values.clear();
  }
}

class _CsvSensorField {
  const _CsvSensorField({
    required this.prefix,
    required this.label,
    this.unit,
  });

  final String prefix;
  final String label;
  final String? unit;

  String formatValue(String value) {
    final suffix = unit == null ? '' : ' $unit';
    return '$label:$value$suffix';
  }
}

class UnifiedAcquisitionCsvLoggerException implements Exception {
  const UnifiedAcquisitionCsvLoggerException(this.message);

  final String message;

  @override
  String toString() => message;
}
