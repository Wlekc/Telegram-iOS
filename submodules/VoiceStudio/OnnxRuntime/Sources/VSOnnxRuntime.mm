#import "VSOnnxRuntime.h"

#import <onnxruntime/onnxruntime_cxx_api.h>

#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

char *DuplicateString(const std::string &value) {
  char *copy = static_cast<char *>(std::malloc(value.size() + 1));
  if (copy != nullptr) {
    std::memcpy(copy, value.c_str(), value.size() + 1);
  }
  return copy;
}

bool IsAudioInputName(const std::string &name) {
  return name == "audio" || name == "input" || name == "audio_input" || name == "waveform" || name == "x";
}

bool IsF0InputName(const std::string &name) {
  return name == "f0" || name == "pitchf" || name == "pitch" || name == "f0_fine";
}

/// Element count of a fixed-shape tensor input, or -1 when any dimension is dynamic.
int64_t FixedElementCount(Ort::Session &session, size_t index) {
  Ort::TypeInfo typeInfo = session.GetInputTypeInfo(index);
  auto shapeInfo = typeInfo.GetTensorTypeAndShapeInfo();
  int64_t count = 1;
  for (int64_t dim : shapeInfo.GetShape()) {
    if (dim <= 0) {
      return -1;
    }
    count *= dim;
  }
  return count;
}

} // namespace

Ort::SessionOptions MakeSessionOptions() {
  Ort::SessionOptions options;
  // A handful of intra-op threads is the sweet spot on phone silicon: enough to feed the
  // units without turning the whole recording into a thermal event.
  options.SetIntraOpNumThreads(4);
  options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
  return options;
}

struct VSOnnxSession {
  Ort::Env env;
  Ort::AllocatorWithDefaultOptions allocator;
  Ort::SessionOptions options;
  Ort::Session session;
  std::vector<std::string> inputNames;
  std::vector<std::string> outputNames;

  explicit VSOnnxSession(const char *modelPath)
      : env(ORT_LOGGING_LEVEL_WARNING, "VoiceStudioOnnx"),
        allocator(),
        options(MakeSessionOptions()),
        session(env, modelPath, options) {
    const size_t count = session.GetInputCount();
    inputNames.reserve(count);
    for (size_t i = 0; i < count; i++) {
      Ort::AllocatedStringPtr allocatedName = session.GetInputNameAllocated(i, allocator);
      inputNames.emplace_back(allocatedName.get());
    }
    const size_t outputCount = session.GetOutputCount();
    outputNames.reserve(outputCount);
    for (size_t i = 0; i < outputCount; i++) {
      Ort::AllocatedStringPtr allocatedName = session.GetOutputNameAllocated(i, allocator);
      outputNames.emplace_back(allocatedName.get());
    }
  }
};

extern "C" VSOnnxSession *vs_onnx_session_create(const char *model_path, char **error_out) {
  if (error_out != nullptr) {
    *error_out = nullptr;
  }
  if (model_path == nullptr || model_path[0] == '\0') {
    if (error_out != nullptr) {
      *error_out = DuplicateString("empty model path");
    }
    return nullptr;
  }
  try {
    VSOnnxSession *created = new VSOnnxSession(model_path);
    return created;
  } catch (const Ort::Exception &exception) {
    if (error_out != nullptr) {
      *error_out = DuplicateString(exception.what());
    }
    return nullptr;
  } catch (...) {
    if (error_out != nullptr) {
      *error_out = DuplicateString("unknown error while creating the ONNX session");
    }
    return nullptr;
  }
}

extern "C" void vs_onnx_session_destroy(VSOnnxSession *session) {
  delete session;
}

extern "C" int32_t vs_onnx_session_input_count(VSOnnxSession *session) {
  if (session == nullptr) {
    return 0;
  }
  return static_cast<int32_t>(session->inputNames.size());
}

extern "C" const char *vs_onnx_session_input_name(VSOnnxSession *session, int32_t index) {
  if (session == nullptr || index < 0 || static_cast<size_t>(index) >= session->inputNames.size()) {
    return "";
  }
  return session->inputNames[static_cast<size_t>(index)].c_str();
}

extern "C" int32_t vs_onnx_session_input_shape(VSOnnxSession *session, int32_t index, int64_t *out_shape) {
  if (session == nullptr || out_shape == nullptr || index < 0 ||
      static_cast<size_t>(index) >= session->inputNames.size()) {
    return 0;
  }
  try {
    Ort::TypeInfo typeInfo = session->session.GetInputTypeInfo(static_cast<size_t>(index));
    auto shapeInfo = typeInfo.GetTensorTypeAndShapeInfo();
    const std::vector<int64_t> dims = shapeInfo.GetShape();
    const size_t stored = std::min<size_t>(dims.size(), 4);
    for (size_t i = 0; i < stored; i++) {
      out_shape[i] = dims[i];
    }
    return static_cast<int32_t>(dims.size());
  } catch (...) {
    return 0;
  }
}

extern "C" int32_t vs_onnx_session_run(VSOnnxSession *session,
                                       const float *audio, int64_t audio_count,
                                       const float *f0, int64_t f0_count,
                                       float **out_samples, int64_t *out_count,
                                       char **error_out) {
  if (error_out != nullptr) {
    *error_out = nullptr;
  }
  if (out_samples != nullptr) {
    *out_samples = nullptr;
  }
  if (out_count != nullptr) {
    *out_count = 0;
  }
  if (session == nullptr || audio == nullptr || audio_count <= 0 || out_samples == nullptr || out_count == nullptr) {
    if (error_out != nullptr) {
      *error_out = DuplicateString("invalid run arguments");
    }
    return 1;
  }

  try {
    // Pick the waveform input by the names voice graphs actually use, then refuse anything
    // else required that we cannot honestly feed (content features, speaker embeddings...).
    const std::string *audioName = nullptr;
    const std::string *f0Name = nullptr;
    size_t audioIndex = 0;
    size_t f0Index = 0;
    std::string unsupported;
    for (size_t inputIndex = 0; inputIndex < session->inputNames.size(); inputIndex++) {
      const std::string &name = session->inputNames[inputIndex];
      if (audioName == nullptr && IsAudioInputName(name)) {
        audioName = &name;
        audioIndex = inputIndex;
      } else if (f0Name == nullptr && IsF0InputName(name)) {
        f0Name = &name;
        f0Index = inputIndex;
      } else if (!unsupported.empty()) {
        unsupported += ", ";
        unsupported += name;
      } else {
        unsupported = name;
      }
    }
    // A graph with exactly one float tensor input is a waveform graph by
    // construction, whatever its author named the input ("wav", "signal",
    // traced names...). Accept it instead of refusing on the name alone.
    if (audioName == nullptr && session->inputNames.size() == 1 && unsupported == session->inputNames[0]) {
      const auto elementType = session->session.GetInputTypeInfo(0).GetTensorTypeAndShapeInfo().GetElementType();
      if (elementType == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
        audioName = &session->inputNames[0];
        audioIndex = 0;
        unsupported.clear();
      }
    }
    if (audioName == nullptr) {
      if (error_out != nullptr) {
        std::string names;
        for (const std::string &name : session->inputNames) {
          if (!names.empty()) {
            names += ", ";
          }
          names += name;
        }
        *error_out = DuplicateString(std::string("graph has no audio/input waveform input (inputs: ") + names + ")");
      }
      return 2;
    }
    if (!unsupported.empty()) {
      if (error_out != nullptr) {
        *error_out = DuplicateString(std::string("graph needs inputs this runner does not feed: ") + unsupported);
      }
      return 2;
    }

    Ort::MemoryInfo memoryInfo = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);

    std::vector<float> paddedAudio;
    const float *audioData = audio;
    int64_t audioElements = audio_count;
    std::vector<int64_t> audioShape;
    const int64_t fixedAudio = FixedElementCount(session->session, audioIndex);
    if (fixedAudio > 0) {
      paddedAudio.assign(static_cast<size_t>(fixedAudio), 0.0f);
      const int64_t copied = std::min(fixedAudio, audio_count);
      std::memcpy(paddedAudio.data(), audio, static_cast<size_t>(copied) * sizeof(float));
      audioData = paddedAudio.data();
      audioElements = fixedAudio;
      // A fixed shape's rank is fixed too; [1, N] covers the waveform graphs in practice,
      // and anything else fails inside Run with a precise message rather than here.
      audioShape = {1, audioElements};
      if (fixedAudio == 1) {
        audioShape = {1};
      }
    } else {
      audioShape = {1, audio_count};
    }

    std::vector<Ort::Value> inputs;
    std::vector<const char *> inputNames;
    inputs.reserve(f0Name != nullptr && f0 != nullptr ? 2 : 1);
    inputs.push_back(Ort::Value::CreateTensor<float>(memoryInfo, const_cast<float *>(audioData), static_cast<size_t>(audioElements), audioShape.data(), audioShape.size()));
    inputNames.push_back(audioName->c_str());

    std::vector<float> paddedF0;
    if (f0Name != nullptr && f0 != nullptr && f0_count > 0) {
      const float *f0Data = f0;
      int64_t f0Elements = f0_count;
      const int64_t fixedF0 = FixedElementCount(session->session, f0Index);
      if (fixedF0 > 0) {
        paddedF0.assign(static_cast<size_t>(fixedF0), 0.0f);
        const int64_t copied = std::min(fixedF0, f0_count);
        std::memcpy(paddedF0.data(), f0, static_cast<size_t>(copied) * sizeof(float));
        f0Data = paddedF0.data();
        f0Elements = fixedF0;
      }
      const std::vector<int64_t> f0Shape = {1, f0Elements};
      inputs.push_back(Ort::Value::CreateTensor<float>(memoryInfo, const_cast<float *>(f0Data), static_cast<size_t>(f0Elements), f0Shape.data(), f0Shape.size()));
      inputNames.push_back(f0Name->c_str());
    } else if (f0Name != nullptr) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph needs an f0 input but none was provided");
      }
      return 2;
    }

    if (session->outputNames.empty()) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph has no outputs");
      }
      return 2;
    }
    const char *outputNamePtrs[] = {session->outputNames[0].c_str()};
    std::vector<Ort::Value> outputs = session->session.Run(Ort::RunOptions{nullptr}, inputNames.data(), inputs.data(), inputs.size(), outputNamePtrs, 1);
    if (outputs.empty() || !outputs[0].IsTensor()) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph produced no tensor output");
      }
      return 3;
    }

    auto outputInfo = outputs[0].GetTensorTypeAndShapeInfo();
    if (outputInfo.GetElementType() != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph output is not float32 audio");
      }
      return 3;
    }

    const int64_t count = static_cast<int64_t>(outputInfo.GetElementCount());
    float *copy = static_cast<float *>(std::malloc(sizeof(float) * static_cast<size_t>(std::max<int64_t>(count, 1))));
    if (copy == nullptr) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("out of memory copying the model output");
      }
      return 4;
    }
    std::memcpy(copy, outputs[0].GetTensorData<float>(), sizeof(float) * static_cast<size_t>(count));
    *out_samples = copy;
    *out_count = count;
    return 0;
  } catch (const Ort::Exception &exception) {
    if (error_out != nullptr) {
      *error_out = DuplicateString(exception.what());
    }
    return 5;
  } catch (...) {
    if (error_out != nullptr) {
      *error_out = DuplicateString("unknown error during ONNX inference");
    }
    return 6;
  }
}

struct VSOnnxRun {
  VSOnnxSession *session;
  Ort::MemoryInfo memoryInfo;
  std::vector<std::string> names;
  std::vector<Ort::Value> values;

  explicit VSOnnxRun(VSOnnxSession *owner)
      : session(owner), memoryInfo(Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault)) {}
};

namespace {

int64_t ElementCount(const int64_t *shape, int32_t rank) {
  int64_t count = 1;
  for (int32_t i = 0; i < rank; i++) {
    count *= shape[i];
  }
  return count;
}

} // namespace

extern "C" VSOnnxRun *vs_onnx_run_create(VSOnnxSession *session) {
  if (session == nullptr) {
    return nullptr;
  }
  return new VSOnnxRun(session);
}

extern "C" void vs_onnx_run_destroy(VSOnnxRun *run) {
  delete run;
}

extern "C" void vs_onnx_run_add_f32(VSOnnxRun *run, const char *name, const float *data, const int64_t *shape, int32_t rank) {
  if (run == nullptr || name == nullptr || data == nullptr || shape == nullptr || rank <= 0) {
    return;
  }
  run->names.emplace_back(name);
  run->values.push_back(Ort::Value::CreateTensor<float>(run->memoryInfo, const_cast<float *>(data), static_cast<size_t>(ElementCount(shape, rank)), shape, static_cast<size_t>(rank)));
}

extern "C" void vs_onnx_run_add_i64(VSOnnxRun *run, const char *name, const int64_t *data, const int64_t *shape, int32_t rank) {
  if (run == nullptr || name == nullptr || data == nullptr || shape == nullptr || rank <= 0) {
    return;
  }
  run->names.emplace_back(name);
  run->values.push_back(Ort::Value::CreateTensor<int64_t>(run->memoryInfo, const_cast<int64_t *>(data), static_cast<size_t>(ElementCount(shape, rank)), shape, static_cast<size_t>(rank)));
}

extern "C" int32_t vs_onnx_run_execute(VSOnnxRun *run,
                                       float **out_samples, int64_t *out_count,
                                       int64_t *out_shape, int32_t *out_rank,
                                       char **error_out) {
  if (error_out != nullptr) {
    *error_out = nullptr;
  }
  if (run == nullptr || run->session == nullptr || out_samples == nullptr || out_count == nullptr) {
    if (error_out != nullptr) {
      *error_out = DuplicateString("invalid multi-run arguments");
    }
    return 1;
  }
  *out_samples = nullptr;
  *out_count = 0;
  if (out_rank != nullptr) {
    *out_rank = 0;
  }

  try {
    std::vector<const char *> namePtrs;
    namePtrs.reserve(run->names.size());
    for (const std::string &name : run->names) {
      namePtrs.push_back(name.c_str());
    }
    if (run->session->outputNames.empty()) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph has no outputs");
      }
      return 2;
    }
    const char *outputNamePtrs[] = {run->session->outputNames[0].c_str()};
    std::vector<Ort::Value> outputs = run->session->session.Run(
        Ort::RunOptions{nullptr}, namePtrs.data(), run->values.data(), run->values.size(), outputNamePtrs, 1);
    if (outputs.empty() || !outputs[0].IsTensor()) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph produced no tensor output");
      }
      return 3;
    }
    auto info = outputs[0].GetTensorTypeAndShapeInfo();
    if (info.GetElementType() != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("graph output is not float32");
      }
      return 3;
    }
    const int64_t count = static_cast<int64_t>(info.GetElementCount());
    float *copy = static_cast<float *>(std::malloc(sizeof(float) * static_cast<size_t>(std::max<int64_t>(count, 1))));
    if (copy == nullptr) {
      if (error_out != nullptr) {
        *error_out = DuplicateString("out of memory copying the model output");
      }
      return 4;
    }
    std::memcpy(copy, outputs[0].GetTensorData<float>(), sizeof(float) * static_cast<size_t>(count));
    *out_samples = copy;
    *out_count = count;
    if (out_shape != nullptr) {
      const std::vector<int64_t> dims = info.GetShape();
      const size_t stored = std::min<size_t>(dims.size(), 4);
      for (size_t i = 0; i < stored; i++) {
        out_shape[i] = dims[i];
      }
      if (out_rank != nullptr) {
        *out_rank = static_cast<int32_t>(dims.size());
      }
    }
    return 0;
  } catch (const Ort::Exception &exception) {
    if (error_out != nullptr) {
      *error_out = DuplicateString(exception.what());
    }
    return 5;
  } catch (...) {
    if (error_out != nullptr) {
      *error_out = DuplicateString("unknown error during ONNX inference");
    }
    return 6;
  }
}

extern "C" void vs_onnx_free_samples(float *samples) {
  std::free(samples);
}

extern "C" void vs_onnx_free_string(char *string) {
  std::free(string);
}
