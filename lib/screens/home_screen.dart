import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../models/project.dart';
import '../services/ffmpeg_service.dart';
import '../services/project_store.dart';
import '../theme.dart';
import 'editor_screen.dart';

/// Home: list of saved projects + a big "New Project" button.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<ProjectData> _projects = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final projects = await ProjectStore.loadAll();
    if (mounted) {
      setState(() {
        _projects = projects;
        _loading = false;
      });
    }
  }

  String _fmtDuration(double ms) {
    final total = (ms / 1000).round();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _fmtDate(DateTime date) {
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${date.day} ${months[date.month - 1]} ${date.year}';
  }

  Future<void> _newProject() async {
    final picked = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (picked == null) return;
    // Copy into app storage so the project survives gallery/cache cleanup.
    var videoPath = picked.path;
    try {
      videoPath = await ProjectStore.copyMediaToAppStorage(picked.path);
    } catch (_) {
      // Fall back to the picked path if the copy fails.
    }
    final duration = await FfmpegService.getDurationMs(videoPath) ?? 0;
    if (duration <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not read that video.')),
        );
      }
      return;
    }
    final clip = VideoClip(path: videoPath, durationMs: duration);
    clip.thumbnailPath = await FfmpegService.makeThumbnail(
      videoPath,
      (duration / 2).round(),
    );
    final project = ProjectData(
      id: ProjectStore.newId(),
      name: 'Untitled Project',
      createdAt: DateTime.now(),
      clips: [clip],
    );
    await ProjectStore.save(project);
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => EditorScreen(project: project)),
    );
    _reload();
  }

  Future<void> _renameProject(ProjectData project) async {
    final controller = TextEditingController(text: project.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename project'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(hintText: 'Project name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) {
      project.name = name;
      await ProjectStore.save(project);
      _reload();
    }
  }

  Future<void> _duplicateProject(ProjectData project) async {
    try {
      final data = Map<String, dynamic>.from(project.toJson());
      data['id'] = ProjectStore.newId();
      data['name'] = 'Copy of ${project.name}';
      final copy = ProjectData.fromJson(data);
      await ProjectStore.save(copy);
      _reload();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Duplicated as "${copy.name}".')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not duplicate project.')),
        );
      }
    }
  }

  Widget _projectThumb(ProjectData project) {
    final thumb = project.clips.isNotEmpty
        ? project.clips.first.thumbnailPath
        : null;
    final file = thumb != null ? File(thumb) : null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: 56,
        height: 44,
        color: EdivisonTheme.accentSoft,
        child: file != null && file.existsSync()
            ? Image.file(file, fit: BoxFit.cover)
            : const Icon(Icons.movie, color: EdivisonTheme.accentDark),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: EdivisonTheme.accent,
                borderRadius: BorderRadius.circular(10),
              ),
              alignment: Alignment.center,
              child: const Text(
                'E',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 20,
                ),
              ),
            ),
            const SizedBox(width: 10),
            const Text('Edivison'),
          ],
        ),
      ),
      body: _loading
          ? const Center(
              child: CircularProgressIndicator(
                color: EdivisonTheme.accent,
              ),
            )
          : RefreshIndicator(
              onRefresh: _reload,
              color: EdivisonTheme.accent,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                children: [
                  _newProjectCard(),
                  const SizedBox(height: 20),
                  const Text(
                    'My Projects',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_projects.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Text(
                        'No projects yet. Tap "New Project" and pick a '
                        'video to start editing.',
                        style: TextStyle(color: EdivisonTheme.textMuted),
                        textAlign: TextAlign.center,
                      ),
                    )
                  else
                    for (final project in _projects)
                      _projectCard(project),
                  const SizedBox(height: 16),
                  const Text(
                    'Free forever • No account • No watermark\n'
                    'Videos are edited on your phone — nothing is uploaded.',
                    style: TextStyle(
                      color: EdivisonTheme.textMuted,
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
    );
  }

  Widget _newProjectCard() {
    return GestureDetector(
      onTap: _newProject,
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: EdivisonTheme.surface,
          borderRadius: BorderRadius.circular(18),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: EdivisonTheme.accentSoft,
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Icon(
                Icons.add,
                color: EdivisonTheme.accentDark,
                size: 28,
              ),
            ),
            const SizedBox(width: 14),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'New Project',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 3),
                  Text(
                    'Pick a video and start editing',
                    style: TextStyle(
                      color: EdivisonTheme.textMuted,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(
              Icons.arrow_forward_ios,
              size: 16,
              color: EdivisonTheme.textMuted,
            ),
          ],
        ),
      ),
    );
  }

  Widget _projectCard(ProjectData project) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: EdivisonTheme.surface,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: EdivisonTheme.track),
      ),
      child: ListTile(
        leading: _projectThumb(project),
        title: Text(
          project.name,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          '${project.clips.length} clip${project.clips.length == 1 ? '' : 's'}'
          ' • ${_fmtDuration(project.totalMs)}'
          ' • ${_fmtDate(project.createdAt)}',
          style: const TextStyle(color: EdivisonTheme.textMuted),
        ),
        trailing: PopupMenuButton<String>(
          onSelected: (value) async {
            if (value == 'rename') {
              _renameProject(project);
            } else if (value == 'duplicate') {
              _duplicateProject(project);
            } else if (value == 'delete') {
              await ProjectStore.delete(project.id);
              _reload();
            }
          },
          itemBuilder: (context) => const [
            PopupMenuItem(value: 'rename', child: Text('Rename')),
            PopupMenuItem(value: 'duplicate', child: Text('Duplicate')),
            PopupMenuItem(value: 'delete', child: Text('Delete')),
          ],
        ),
        onTap: () async {
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => EditorScreen(project: project),
            ),
          );
          _reload();
        },
      ),
    );
  }
}
