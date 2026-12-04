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
        // Skip projects whose videos are gone (deleted from the gallery).
        if (data.clips.isEmpty ||
            data.clips.every((c) => File(c.path).existsSync())) {
          projects.add(data);
        }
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
