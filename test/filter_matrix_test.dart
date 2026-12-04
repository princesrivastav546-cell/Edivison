import 'package:edivison/models/project.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const identity16 = <double>[
    1, 0, 0, 0, //
    0, 1, 0, 0, //
    0, 0, 1, 0, //
    0, 0, 0, 1,
  ];
  const zero4 = <double>[0, 0, 0, 0];

  void expectMatrix(
    ({List<double> matrix16, List<double> offset4}) result,
    List<double> matrix16,
    List<double> offset4,
  ) {
    expect(result.matrix16.length, 16);
    expect(result.offset4.length, 4);
    for (var i = 0; i < 16; i++) {
      expect(result.matrix16[i], closeTo(matrix16[i], 1e-9));
    }
    for (var i = 0; i < 4; i++) {
      expect(result.offset4[i], closeTo(offset4[i], 1e-9));
    }
  }

  ({List<double> matrix16, List<double> offset4}) combined(
    String presetId, {
    required double intensity,
    double brightness = 0,
    double contrast = 1,
    double saturation = 1,
  }) =>
      FilterPreset.combinedMatrix(
        preset: FilterPreset.byId(presetId),
        intensity: intensity,
        brightness: brightness,
        contrast: contrast,
        saturation: saturation,
      );

  test('none at intensity 1 with neutral adjustments is identity', () {
    expectMatrix(combined('none', intensity: 1), identity16, zero4);
  });

  test('bright at intensity 0 is identity', () {
    expectMatrix(combined('bright', intensity: 0), identity16, zero4);
  });

  test('bright at intensity 1 is the bright matrix', () {
    expectMatrix(
      combined('bright', intensity: 1),
      <double>[
        1.1, 0, 0, 0, //
        0, 1.1, 0, 0, //
        0, 0, 1.1, 0, //
        0, 0, 0, 1,
      ],
      <double>[28, 28, 28, 0],
    );
  });

  test('mono below 0.5 is identity, at 0.6 is the mono matrix', () {
    expectMatrix(combined('mono', intensity: 0.4), identity16, zero4);
    expectMatrix(
      combined('mono', intensity: 0.6),
      <double>[
        0.33, 0.33, 0.33, 0, //
        0.33, 0.33, 0.33, 0, //
        0.33, 0.33, 0.33, 0, //
        0, 0, 0, 1,
      ],
      zero4,
    );
  });

  test('sepia below 0.5 is identity, at 0.5 is the sepia matrix', () {
    expectMatrix(combined('sepia', intensity: 0.49), identity16, zero4);
    expectMatrix(
      combined('sepia', intensity: 0.5),
      <double>[
        0.393, 0.769, 0.189, 0, //
        0.349, 0.686, 0.168, 0, //
        0.272, 0.534, 0.131, 0, //
        0, 0, 0, 1,
      ],
      zero4,
    );
  });

  test('saturation 2.0 doubles colour away from luma', () {
    // out = luma + 2*(in - luma): R row [0.299+0.701*2, 0.587*(1-2),
    // 0.114*(1-2)] = [1.701, -0.587, -0.114], and likewise for G/B.
    expectMatrix(
      combined('none', intensity: 1, saturation: 2),
      <double>[
        1.701, -0.587, -0.114, 0, //
        -0.299, 1.413, -0.114, 0, //
        -0.299, -0.587, 1.886, 0, //
        0, 0, 0, 1,
      ],
      zero4,
    );
  });

  test('saturation 0.0 collapses to luma grey', () {
    expectMatrix(
      combined('none', intensity: 1, saturation: 0),
      <double>[
        0.299, 0.587, 0.114, 0, //
        0.299, 0.587, 0.114, 0, //
        0.299, 0.587, 0.114, 0, //
        0, 0, 0, 1,
      ],
      zero4,
    );
  });

  test('brightness shifts the RGB offsets', () {
    // brightness 0.1 adds 0.1 * 255 = 25.5 to each RGB offset.
    expectMatrix(
      combined('none', intensity: 1, brightness: 0.1),
      identity16,
      <double>[25.5, 25.5, 25.5, 0],
    );
  });

  test('contrast 2.0 scales around mid-grey', () {
    // out = 2*in + 127.5*(1-2) = 2*in - 127.5.
    expectMatrix(
      combined('none', intensity: 1, contrast: 2),
      <double>[
        2, 0, 0, 0, //
        0, 2, 0, 0, //
        0, 0, 2, 0, //
        0, 0, 0, 1,
      ],
      <double>[-127.5, -127.5, -127.5, 0],
    );
  });
}
