#!/bin/bash
# Download only the requested direction. Staging and the final model share a volume.
set -euo pipefail
umask 077
root="$1"
case "${2:-}" in
    zh_en) digest=62e7af5a3a48b530e47b7b3e5c78c2de79073ecd815750d2bf3ab35b4a67da2d ;;
    en_zh) digest=433e7c4f034d87fbe2353161e05f18646d7999452f801a4e1f0378522b9850ab ;;
    *) echo '请选择有效的翻译方向。' >&2; exit 2 ;;
esac
folder="translate-${2}-1_9"
mkdir -p "$root"
stage="$(mktemp -d "$root/.install-XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT TERM

fetch() {
    curl -q -fsSL --proto '=https' --retry 2 --connect-timeout 15 --max-time 300 "$1" -o "$2"
    printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c - >/dev/null
}

if ! "$root/runtime/bin/python" -I -B -c 'import ctranslate2, sentencepiece' 2>/dev/null; then
    echo '准备共享运行环境'
    # Fresh Macs need neither Homebrew nor a prior Python installation.
    if command -v uv >/dev/null; then
        uv="$(command -v uv)"
    else
        case "$(uname -m)" in
            arm64)
                wheel='0d/a2/664a338aefe009f6e38e47455ee2f64a21da7ad431dbcaf8b45d8b1a2b7a/uv-0.9.26-py3-none-macosx_11_0_arm64.whl'
                hash=1b012e6c4dfe767f818cbb6f47d02c207c9b0c82fee69a5de6d26ffb26a3ef3c ;;
            x86_64)
                wheel='a5/8b/68ac5825a615a8697e324f52ac0b92feb47a0ec36a63759c5f2931f0c3a0/uv-0.9.26-py3-none-macosx_10_12_x86_64.whl'
                hash=b815e3b26eeed00e00f831343daba7a9d99c1506883c189453bb4d215f54faac ;;
            *) exit 2 ;;
        esac
        fetch "https://files.pythonhosted.org/packages/$wheel" "$stage/tool.zip" "$hash"
        unzip -qj "$stage/tool.zip" 'uv-0.9.26.data/scripts/uv' -d "$stage"
        uv="$stage/uv"
        chmod 700 "$uv"
    fi
    export UV_NO_CONFIG=1 UV_NO_PROGRESS=1 UV_PYTHON_INSTALL_DIR="$root/python"
    "$uv" venv --relocatable --python 3.11 "$stage/runtime"
    "$uv" pip install --python "$stage/runtime/bin/python" --only-binary :all: \
        ctranslate2==4.6.3 sentencepiece==0.2.1 numpy==2.3.5 setuptools==80.10.2 pyyaml==6.0.5
    "$stage/runtime/bin/python" -I -B -c 'import ctranslate2, sentencepiece'
    if [[ -e "$root/runtime" ]]; then mv "$root/runtime" "$stage/old-runtime"; fi
    mv "$stage/runtime" "$root/runtime"
fi

echo '下载并校验翻译包'
fetch "https://argos-net.com/v1/$folder.argosmodel" "$stage/model.zip" "$digest"
echo '解压并验证模型'
unzip -q "$stage/model.zip" "$folder/model/*" "$folder/sentencepiece.model" "$folder/README.md" "$folder/metadata.json" -d "$stage"
"$root/runtime/bin/python" -I -B - "$stage/$folder" <<'PY'
import ctranslate2, sentencepiece, sys
path = sys.argv[1]
sentencepiece.SentencePieceProcessor(model_file=path + '/sentencepiece.model')
ctranslate2.Translator(path + '/model', device='cpu')
PY
if [[ -e "$root/$folder" ]]; then mv "$root/$folder" "$stage/old-model"; fi
mv "$stage/$folder" "$root/$folder"
