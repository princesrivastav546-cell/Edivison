import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/project.dart';

/// Saves and loads projects as JSON files in the app documents directory.
/// No account or server is involved — everything stays on the phone.
class ProjectStore {
  ProjectStore._();

  static Future<Directory> get _projectsDir async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'projects'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<void> save(ProjectData project) async {
    final dir = await _projectsDir;
    final file = File(p.join(dir.path, '${project.id}.json'));
    await file.writeAsString(project.toJsonString());
  }

  /// Copies a picked media file into the app documents directory so the
  /// project does not break when Android cleans the gallery/cache path
  /// the file was picked from (P0-13). Returns the path of the copy.
  /// Call this on import (video, music, voiceover) and store the
  /// returned path in the project instead of the picked path.
  static Future<String> copyMediaToAppStorage(String sourcePath) async {
    final source = File(sourcePath);
    final docs = await getApplicationDocumentsDirectory();
    final mediaDir = Directory(p.join(docs.path, 'media'));
    if (!await mediaDir.exists()) await mediaDir.create(recursive: true);
    final base = p.basename(sourcePath).replaceAll(
          RegExp(r'[^A-Za-z0-9._-]'),
          '_',
        );
    final stamp = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    var destPath = p.join(mediaDir.path, '${stamp}_$base');
    var n = 1;
    while (await File(destPath).exists()) {
      destPath = p.join(mediaDir.path, '${stamp}_${n}_$base');
      n++;
    }
    final dest = await source.copy(destPath);
    return dest.path;
  }

  static Future<List<ProjectData>> loadAll() async {
    final dir = await _projectsDir;
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList();
    final projects = <ProjectData>[];
    for (final file in files) {
      try {
        final data = ProjectData.fromJsonString(await file.readAsString());
        // Keep the project even when its media is gone (P0-13): the
        // project is listed with ProjectData.hasMissingMedia == true so
        // the user can relink or delete it, instead of it silently
        // vanishing from Home.
        projects.add(data);
      } catch (_) {
        // Ignore a broken project file rather than crashing the list.
      }
    }
    projects.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return projects;
  }

  static Future<void> delete(String projectId) async {
    final dir = await _projectsDir;
    final file = File(p.join(dir.path, '$projectId.json'));
    if (await file.exists()) await file.delete();
  }

  /// A short random id for a new project.
  static String newId() =>
      DateTime.now().millisecondsSinceEpoch.toRadixString(36);
}
