#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Minimal ABI-stable ONNX Runtime C API v17 table (Linux x86_64).
// Matches OrtApi slots 0..102 exactly.

typedef struct OrtEnv OrtEnv;
typedef struct OrtStatus OrtStatus;
typedef struct OrtMemoryInfo OrtMemoryInfo;
typedef struct OrtSession OrtSession;
typedef struct OrtValue OrtValue;
typedef struct OrtRunOptions OrtRunOptions;
typedef struct OrtTypeInfo OrtTypeInfo;
typedef struct OrtTensorTypeAndShapeInfo OrtTensorTypeAndShapeInfo;
typedef struct OrtSessionOptions OrtSessionOptions;
typedef struct OrtCustomOpDomain OrtCustomOpDomain;
typedef struct OrtAllocator OrtAllocator;

typedef OrtStatus* OrtStatusPtr;

typedef enum ONNXTensorElementDataType {
    ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED = 0,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT = 1,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8 = 2,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8 = 3,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT16 = 4,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_INT16 = 5,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32 = 6,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 = 7,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_STRING = 8,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL = 9,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16 = 10,
    ONNX_TENSOR_ELEMENT_DATA_TYPE_DOUBLE = 11
} ONNXTensorElementDataType;

typedef enum OrtLoggingLevel {
    ORT_LOGGING_LEVEL_VERBOSE = 0,
    ORT_LOGGING_LEVEL_INFO = 1,
    ORT_LOGGING_LEVEL_WARNING = 2,
    ORT_LOGGING_LEVEL_ERROR = 3,
    ORT_LOGGING_LEVEL_FATAL = 4
} OrtLoggingLevel;

typedef enum OrtAllocatorType {
    OrtInvalidAllocator = -1,
    OrtDeviceAllocator = 0,
    OrtArenaAllocator = 1
} OrtAllocatorType;

typedef enum OrtMemType {
    OrtMemTypeCPUInput = -2,
    OrtMemTypeCPUOutput = -1,
    OrtMemTypeDefault = 0
} OrtMemType;

typedef struct OrtApi {
    void* f0_CreateStatus;
    void* f1_GetErrorCode;
    const char* (*GetErrorMessage)(const OrtStatus* status);                                   // 2
    OrtStatusPtr (*CreateEnv)(OrtLoggingLevel log_severity_level, const char* logid, OrtEnv** out); // 3
    void* f4_CreateEnvWithCustomLogger;
    void* f5_EnableTelemetryEvents;
    void* f6_DisableTelemetryEvents;
    OrtStatusPtr (*CreateSession)(const OrtEnv* env, const char* model_path, const OrtSessionOptions* options, OrtSession** out); // 7
    void* f8_CreateSessionFromArray;
    OrtStatusPtr (*Run)(OrtSession* session, const OrtRunOptions* run_options,
                        const char* const* input_names, const OrtValue* const* inputs, size_t input_len,
                        const char* const* output_names, size_t output_names_len, OrtValue** outputs); // 9
    OrtStatusPtr (*CreateSessionOptions)(OrtSessionOptions** options);                         // 10
    void* f11_SetOptimizedModelFilePath;
    void* f12_CloneSessionOptions;
    void* f13_SetSessionExecutionMode;
    void* f14_EnableProfiling;
    void* f15_DisableProfiling;
    void* f16_EnableMemPattern;
    OrtStatusPtr (*DisableMemPattern)(OrtSessionOptions* options);                             // 17
    void* f18_EnableCpuMemArena;
    OrtStatusPtr (*DisableCpuMemArena)(OrtSessionOptions* options);                            // 19
    void* f20_SetSessionLogId;
    void* f21_SetSessionLogVerbosityLevel;
    void* f22_SetSessionLogSeverityLevel;
    void* f23_SetSessionGraphOptimizationLevel;
    OrtStatusPtr (*SetIntraOpNumThreads)(OrtSessionOptions* options, int intra_op_num_threads); // 24
    OrtStatusPtr (*SetInterOpNumThreads)(OrtSessionOptions* options, int inter_op_num_threads); // 25
    void* f26_CreateCustomOpDomain;
    void* f27_CustomOpDomain_Add;
    void* f28_AddCustomOpDomain;
    void* f29_RegisterCustomOpsLibrary;
    OrtStatusPtr (*SessionGetInputCount)(const OrtSession* session, size_t* out);              // 30
    OrtStatusPtr (*SessionGetOutputCount)(const OrtSession* session, size_t* out);             // 31
    void* f32_SessionGetOverridableInitializerCount;
    void* f33_SessionGetInputTypeInfo;
    void* f34_SessionGetOutputTypeInfo;
    void* f35_SessionGetOverridableInitializerTypeInfo;
    OrtStatusPtr (*SessionGetInputName)(const OrtSession* session, size_t index, OrtAllocator* allocator, char** value);  // 36
    OrtStatusPtr (*SessionGetOutputName)(const OrtSession* session, size_t index, OrtAllocator* allocator, char** value); // 37
    void* f38_SessionGetOverridableInitializerName;
    void* f39_CreateRunOptions;
    void* f40_RunOptionsSetRunLogVerbosityLevel;
    void* f41_RunOptionsSetRunLogSeverityLevel;
    void* f42_RunOptionsSetRunTag;
    void* f43_RunOptionsGetRunLogVerbosityLevel;
    void* f44_RunOptionsGetRunLogSeverityLevel;
    void* f45_RunOptionsGetRunTag;
    void* f46_RunOptionsSetTerminate;
    void* f47_RunOptionsUnsetTerminate;
    void* f48_CreateTensorAsOrtValue;
    OrtStatusPtr (*CreateTensorWithDataAsOrtValue)(const OrtMemoryInfo* info, void* p_data, size_t p_data_len,
                                                   const int64_t* shape, size_t shape_len,
                                                   ONNXTensorElementDataType type, OrtValue** out); // 49
    void* f50_IsTensor;
    OrtStatusPtr (*GetTensorMutableData)(OrtValue* value, void** out);                         // 51
    void* f52_FillStringTensor;
    void* f53_GetStringTensorDataLength;
    void* f54_GetStringTensorContent;
    void* f55_CastTypeInfoToTensorInfo;
    void* f56_GetOnnxTypeFromTypeInfo;
    void* f57_CreateTensorTypeAndShapeInfo;
    void* f58_SetTensorElementType;
    void* f59_SetDimensions;
    void* f60_GetTensorElementType;
    OrtStatusPtr (*GetDimensionsCount)(const OrtTensorTypeAndShapeInfo* info, size_t* out);    // 61
    OrtStatusPtr (*GetDimensions)(const OrtTensorTypeAndShapeInfo* info, int64_t* dim_values, size_t dim_values_length); // 62
    void* f63_GetSymbolicDimensions;
    void* f64_GetTensorShapeElementCount;
    OrtStatusPtr (*GetTensorTypeAndShape)(const OrtValue* value, OrtTensorTypeAndShapeInfo** out); // 65
    void* f66_GetTypeInfo;
    void* f67_GetValueType;
    void* f68_CreateMemoryInfo;
    OrtStatusPtr (*CreateCpuMemoryInfo)(OrtAllocatorType type, OrtMemType mem_type, OrtMemoryInfo** out); // 69
    void* f70_CompareMemoryInfo;
    void* f71_MemoryInfoGetName;
    void* f72_MemoryInfoGetId;
    void* f73_MemoryInfoGetMemType;
    void* f74_MemoryInfoGetType;
    void* f75_AllocatorAlloc;
    OrtStatusPtr (*AllocatorFree)(OrtAllocator* ort_allocator, void* p);                       // 76
    void* f77_AllocatorGetInfo;
    OrtStatusPtr (*GetAllocatorWithDefaultOptions)(OrtAllocator** out);                        // 78
    void* f79_AddFreeDimensionOverride;
    void* f80_GetValue;
    void* f81_GetValueCount;
    void* f82_CreateValue;
    void* f83_CreateOpaqueValue;
    void* f84_GetOpaqueValue;
    void* f85_KernelInfoGetAttribute_float;
    void* f86_KernelInfoGetAttribute_int64;
    void* f87_KernelInfoGetAttribute_string;
    void* f88_KernelContext_GetInputCount;
    void* f89_KernelContext_GetOutputCount;
    void* f90_KernelContext_GetInput;
    void* f91_KernelContext_GetOutput;
    void (*ReleaseEnv)(OrtEnv* input);                                                         // 92
    void (*ReleaseStatus)(OrtStatus* input);                                                   // 93
    void (*ReleaseMemoryInfo)(OrtMemoryInfo* input);                                           // 94
    void (*ReleaseSession)(OrtSession* input);                                                 // 95
    void (*ReleaseValue)(OrtValue* input);                                                     // 96
    void (*ReleaseRunOptions)(OrtRunOptions* input);                                           // 97
    void (*ReleaseTypeInfo)(OrtTypeInfo* input);                                               // 98
    void (*ReleaseTensorTypeAndShapeInfo)(OrtTensorTypeAndShapeInfo* input);                   // 99
    void (*ReleaseSessionOptions)(OrtSessionOptions* input);                                   // 100
} OrtApi;

typedef struct OrtApiBase {
    const OrtApi* (*GetApi)(uint32_t version);
    const char* (*GetVersionString)(void);
} OrtApiBase;

#ifdef DSEARCH_HAVE_ORT_STATIC
const OrtApiBase* OrtGetApiBase(void);
#endif

#ifdef __cplusplus
}
#endif
