import 'package:koi_swagger_parser/src/util/utils.dart';
import 'package:test/test.dart';

void main() {
  group('toSnakeCase', () {
    test('保持常见缩写合并后的文件名可读性', () {
      expect(toSnakeCase('IoTDeviceResponse'), 'iot_device_response');
      expect(
        toSnakeCase('ApiResponse_IoTDeviceListResponse_'),
        'api_response_iot_device_list_response',
      );
      expect(toSnakeCase('HTTPValidationError'), 'http_validation_error');
    });
  });
}
