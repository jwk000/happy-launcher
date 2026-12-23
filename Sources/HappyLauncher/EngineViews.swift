import SwiftUI
import UniformTypeIdentifiers

struct PluginDesk: View {
  @ObservedObject var library: PluginLibrary
  @State private var raw = EngineJSON.show(EnginePlugin.examples[0])
  @State private var message = ""
  @State private var replacing = false
  @State private var removing: InstalledTool?
  private var parsed: EnginePlugin? { try? EnginePlugin.parse(raw) }
  private func attempt(_ operation: () throws -> Void) {
    message = ""
    do { try operation() } catch { message = error.localizedDescription }
  }
  private func load() {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.json]
    if p.runModal() == .OK, let url = p.url {
      attempt {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536
        else { throw WorkspaceError.message("请使用 64 KiB 以内的 JSON。") }
        raw = try String(contentsOf: url, encoding: .utf8)
        _ = try EnginePlugin.parse(raw)
        message = "已校验，核对后再安装。"
      }
    }
  }
  private func save() {
    attempt {
      let plugin = try EnginePlugin.parse(raw)
      let p = NSSavePanel()
      p.nameFieldStringValue = plugin.id + ".json"
      p.allowedContentTypes = [.json]
      if p.runModal() == .OK, let url = p.url {
        try EngineJSON.encode(plugin, pretty: true).write(to: url, options: .atomic)
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Button("导入 JSON…", systemImage: "square.and.arrow.down") { load() }
        Menu("载入模板") {
          ForEach(EnginePlugin.examples) { p in
            Button(p.kind.name + " · " + p.name) {
              raw = EngineJSON.show(p)
              message = ""
            }
          }
        }.fixedSize()
        Button("导出…") { save() }
        Spacer()
        Button("校验") {
          attempt {
            _ = try EnginePlugin.parse(raw)
            message = "字段和用途校验通过，请自行核对脚本行为。"
          }
        }
        Button("安装 / 更新") {
          attempt {
            let p = try EnginePlugin.parse(raw)
            if library.tools.contains(where: { $0.id == p.id }) {
              replacing = true
              return
            }
            try library.install(p)
            message = "已安装，请从左侧手动启用。"
          }
        }.buttonStyle(LauncherActionStyle())
      }
      HStack(alignment: .top, spacing: 12) {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            Text("已安装 · \(library.tools.count)").font(.headline)
            if library.tools.isEmpty {
              Text("右侧可直接编辑模板。安装后默认关闭，启用后仍需按任务授权。").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(library.tools) { v in
              VStack(alignment: .leading, spacing: 7) {
                Label(v.plugin.name, systemImage: v.plugin.kind.icon).fontWeight(.semibold)
                Text(v.id).font(.caption.monospaced()).lineLimit(1)
                HStack {
                  Toggle(
                    "启用",
                    isOn: Binding(
                      get: { v.enabled },
                      set: { flag in attempt { try library.enable(v.id, flag) } })
                  ).toggleStyle(.switch).controlSize(.mini)
                  Spacer()
                  Button("编辑") {
                    raw = EngineJSON.show(v.plugin)
                    message = ""
                  }.buttonStyle(.link)
                  Button {
                    removing = v
                  } label: {
                    Image(systemName: "trash")
                  }.buttonStyle(.plain)
                }
              }.padding(10).background(
                Color.launcherAccent.opacity(v.enabled ? 0.12 : 0.035), in: RoundedRectangle(cornerRadius: 10))
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: 196)
        Divider()
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text(parsed?.kind.name ?? "JSON 清单").fontWeight(.medium)
            Spacer()
            Text(parsed.map { String($0.fingerprint.prefix(12)) } ?? "待校验").font(
              .caption.monospaced()
            ).foregroundStyle(.secondary)
          }
          VoiceTextEditor(text: $raw).font(.system(size: 12, design: .monospaced)).padding(6).launcherCard(radius: 9)
          Text(parsed?.summary ?? "编辑后点击校验查看问题。").font(.callout).lineLimit(3).foregroundStyle(
            .secondary)
        }
      }
      Text("脚本以本机用户权限执行，可读写文件或访问网络。请仅安装可信内容。更新、停用或移除会撤销相关任务的授权。").font(.callout).foregroundStyle(
        .orange)
      if !message.isEmpty || !library.error.isEmpty {
        Text(library.error.isEmpty ? message : library.error).lineLimit(2).font(.callout)
      }
    }.confirmationDialog("替换同 ID 插件并停用旧授权？", isPresented: $replacing) {
      Button("更新并停用") {
        attempt {
          try library.install(EnginePlugin.parse(raw), replacing: true)
          message = "已更新，请重新启用。"
        }
      }
    }.confirmationDialog(
      "移除插件并撤销对应授权？",
      isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      presenting: removing
    ) { v in
      Button("移除", role: .destructive) { attempt { try library.remove(v.id) } }
    }
  }
}

struct EngineTrace: View {
  let run: EngineRun
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(run.model ?? "本机规则", systemImage: "cpu").fontWeight(.medium)
        Spacer()
        Text("已用 \(run.calls)/\(run.limit) 轮 · \(run.status.count) 项结果").foregroundStyle(.secondary)
      }
      if let final = run.final { Text(final).textSelection(.enabled) }
      DisclosureGroup("结构化数据和去向") {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(Array(run.status.enumerated()), id: \.offset) { i, record in
            VStack(alignment: .leading, spacing: 5) {
              Text("s\(i+1) · " + record.choice.tool + " · " + record.status.rawValue).font(
                .callout.bold())
              ForEach(record.choice.bindings, id: \.input) { ref in
                Text(ref.source + " → " + ref.input).font(.caption).foregroundStyle(Color.launcherAccent)
              }
              Text(verbatim: EngineJSON.show(record.values)).font(.caption.monospaced())
                .textSelection(.enabled)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }.padding(12).background(Color.launcherAccent.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
  }
}

struct EngineGate: View {
  @ObservedObject var hub: GoalCenter
  @ObservedObject var engine: EngineHost
  let job: GoalJob
  let run: EngineRun
  let step: GoalStep
  @State private var reviewing = false
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if run.revoked {
        Text("旧授权不再有效，请从「智能执行」重新创建任务。")
      } else if !engine.authorized(job.id) {
        EngineScope(run: run)
        Button("核对无误，恢复授权") { engine.reauthorize(job.id) }.buttonStyle(LauncherActionStyle())
      } else {
        if job.state == .decision {
          if let choice = run.pending, choice.tool == "ask" {
            VoiceTextField("补充说明", text: $hub.comments).textFieldStyle(.roundedBorder)
            Text("最多 500 字，会发送给本任务选择的模型。").font(.caption)
            Button("发送补充并继续") { engine.answer(job.id, stepID: step.id, text: hub.comments) }
              .disabled(hub.comments.leTrim.isEmpty || hub.comments.count > 500)
          } else {
            if let pending = run.pending, let (g, args) = try? run.resolve(pending) {
              ForEach(pending.bindings, id: \.input) { b in
                Text(b.source + " → " + b.input).foregroundStyle(Color.launcherAccent)
              }
              if !args.isEmpty {
                Text(verbatim: EngineJSON.show(args)).font(.callout.monospaced()).textSelection(
                  .enabled)
              }
              if let link = g.link {
                Text(link.action.explanation).font(.callout)
                Text(verbatim: link.target).textSelection(.enabled)
                if let name = link.calendarName { Text("目标日历 · " + name) }
                if link.action == .command, let cmd = try? link.command(hub.model.commands.commands)
                {
                  LinkScript(command: cmd)
                }
              } else if let plugin = try? engine.library.resolve(g) {
                if let script = plugin.script {
                  Text("以当前用户权限运行，脚本可访问本机文件和网络。").foregroundStyle(.orange)
                  Text(verbatim: script).font(.caption.monospaced()).textSelection(.enabled)
                }
                if let bundle = plugin.bundleID {
                  Text("打开 " + bundle + (args.isEmpty ? "" : " 并传入上方 JSON 文件。"))
                }
              } else {
                Text(g.tool.summary)
                if g.id=="core.material" {
                    SkillMaterials(tray:hub.model.handoff,locked:true)
                }
              }
            }
            HStack {
              if run.pending != nil { Button("跳过此步") { engine.skip(job.id, stepID: step.id) } }
              Spacer()
              Button(step.attempted ? "已核实，重新调用" : "确认执行") {
                engine.accept(job.id, stepID: step.id)
              }.buttonStyle(LauncherActionStyle())
            }.disabled(engine.busy != nil)
          }
        }
        HStack {
          Button("查看授权") { reviewing.toggle() }.buttonStyle(.link)
          Spacer()
          Button("撤销授权", role: .destructive) { engine.revoke(job.id) }
        }
        if reviewing { EngineScope(run: run) }
      }
    }
  }
}
