// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/lan/lan_panel.dart
// 职责：MingypLan.openPanel() 弹出的原生「局域网对战」底部面板。
//       提供建房、粘贴邀请一键加入、复制邀请文本、切换本机网卡 IP、查看座位与准备状态、
//       修改昵称、设置准备、房主移出成员、离开/解散房间。
// 说明：关闭面板只结束 `openPanel` 返回的 Future，不自动退出已加入的房间。
//       可选参数 maxPlayers / initialName 只给人数固定的原生内置联机游戏（五子棋、斗地主）使用：
//       传了 maxPlayers 就锁定房间人数、不再显示人数下拉；initialName 传空串表示昵称留空由房间按座位编号。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'lan_room_manager.dart';

/// 局域网对战原生面板组件。
class LanRoomPanel extends StatefulWidget {
  /// 构造：[initialPort] 为当前游戏绑定的默认建房端口；[maxPlayers] 锁定房间人数；[initialName] 为昵称初始文字。
  const LanRoomPanel({
    super.key,
    this.initialPort,
    this.maxPlayers,
    this.initialName,
  });

  /// 当前游戏绑定的默认建房端口；为 0 或 null 时填入全局默认端口 7521。
  final int? initialPort;

  /// 固定人数上限（含房主，2～16）；非 null 时建房只能用这个人数且面板不显示人数下拉。
  final int? maxPlayers;

  /// 昵称输入框初始文字；null 时沿用默认的「玩家1」，传空串表示留空、由房间按座位自动编号。
  final String? initialName;

  /// 以便捷静态方法弹出面板；Promise 在面板关闭时完成。
  static Future<void> show(
    BuildContext context, {
    int? initialPort,
    int? maxPlayers,
    String? initialName,
  }) async {
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext sheetContext) => LanRoomPanel(
        initialPort: initialPort,
        maxPlayers: maxPlayers,
        initialName: initialName,
      ),
    );
  }

  @override
  State<LanRoomPanel> createState() => _LanRoomPanelState();
}

class _LanRoomPanelState extends State<LanRoomPanel> {
  final LanRoomManager _manager = LanRoomManager.instance;
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _targetController = TextEditingController();
  final TextEditingController _codeController = TextEditingController();
  final TextEditingController _renameController = TextEditingController();
  // 建房监听端口输入框：初始填当前游戏绑定端口或全局默认端口，房主可临时修改。
  late final TextEditingController _portController;

  StreamSubscription<Map<String, Object?>>? _stateSub;
  // 建房人数上限：面板传了固定人数就用它，否则默认 8 人并可下拉修改。
  late int _maxPlayers;
  bool _busy = false;
  String? _localTip;

  @override
  void initState() {
    super.initState();
    final int initPort = (widget.initialPort != null && widget.initialPort != 0)
        ? widget.initialPort!
        : LanRoomProtocol.defaultPort;
    _portController = TextEditingController(text: '$initPort');
    // 昵称：未指定时沿用默认「玩家1」，指定（可为空串）时按指定值预填。
    _nameController.text = widget.initialName ?? '玩家1';
    // 固定人数只在合法范围内生效，越界退回 8 人。
    final int? fixedPlayers = widget.maxPlayers;
    _maxPlayers = (fixedPlayers != null && fixedPlayers >= 2 && fixedPlayers <= 16)
        ? fixedPlayers
        : 8;
    _stateSub = _manager.stateChanges.listen((Map<String, Object?> state) {
      if (!mounted) return;
      setState(() {});
    });
  }

  @override
  void dispose() {
    unawaited(_stateSub?.cancel());
    _nameController.dispose();
    _targetController.dispose();
    _codeController.dispose();
    _renameController.dispose();
    _portController.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _localTip = null;
    });
    try {
      await action();
    } catch (error) {
      final String message = error is StateError
          ? error.message.toString()
          : error.toString();
      if (mounted) setState(() => _localTip = message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pasteInvite() async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _toast('剪贴板里还没有文本');
      return;
    }
    String addressPart = '';
    String? codePart;
    // 优先解析 mingyplan:// 邀请链接，其次解析「地址：…」「房间码：…」文本行。
    final RegExpMatch? linkMatch = RegExp(
      r'addr=([^&\s]+)&code=([0-9]{4})',
    ).firstMatch(text);
    if (linkMatch != null) {
      addressPart = linkMatch.group(1)!;
      if (addressPart.contains('%')) {
        try {
          addressPart = Uri.decodeComponent(addressPart);
        } catch (_) {}
      }
      codePart = linkMatch.group(2);
    } else {
      final RegExpMatch? addrMatch = RegExp(
        r'地址[：:]\s*([^\s]+)',
      ).firstMatch(text);
      final RegExpMatch? codeMatch = RegExp(
        r'房间码[：:]\s*([0-9]{4})',
      ).firstMatch(text);
      addressPart = addrMatch?.group(1) ?? text.split(RegExp(r'\s+')).first;
      codePart = codeMatch?.group(1);
    }
    // 粘贴结果只把干净的 IP:端口 和 4 位房间码填入各自输入框，方便核对或微调后再加入。
    setState(() {
      _targetController.text = addressPart;
      if (codePart != null) _codeController.text = codePart;
    });
    _toast('已填入地址和房间码，核对无误后点「加入房间」');
  }

  @override
  Widget build(BuildContext context) {
    final Map<String, Object?> state = _manager.getState();
    final bool inRoom = state['inRoom'] == true;
    final bool connecting = state['connecting'] == true;
    final String? error = (state['error'] as String?) ?? _localTip;
    final ThemeData theme = Theme.of(context);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Material(
        color: theme.scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.88,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // 顶部标题栏：关闭仅收起面板，不会退出已加入的房间。
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 8, 6),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.wifi_tethering, color: theme.colorScheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '局域网对战',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭面板（不退出房间）',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                if (connecting) const LinearProgressIndicator(minHeight: 2),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                    child: inRoom
                        ? _buildInRoom(state, theme)
                        : _buildNotInRoom(theme),
                  ),
                ),
                if (error != null && error.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer.withValues(
                        alpha: 0.45,
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      error,
                      style: TextStyle(
                        color: theme.colorScheme.error,
                        fontSize: 13,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNotInRoom(ThemeData theme) {
    final bool disabled = _busy || _manager.getState()['connecting'] == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          controller: _nameController,
          maxLength: 16,
          enabled: !disabled,
          decoration: InputDecoration(
            labelText: '我的昵称',
            hintText: '1～16 个字符',
            // 指定了初始昵称（含空串）时在输入框下方提示留空会按座位自动编号。
            helperText: widget.initialName != null ? '留空则按座位自动编号' : null,
            prefixIcon: const Icon(Icons.person_outline),
          ),
        ),
        const SizedBox(height: 4),
        Card(
          elevation: 0,
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '我是房主 · 创建房间',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                // 人数上限：面板传了固定人数就只显示不可改的一行，否则给下拉框。
                if (widget.maxPlayers != null)
                  Row(
                    children: <Widget>[
                      const Text('人数上限（含自己）'),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '$_maxPlayers 人（本游戏固定）',
                          style: theme.textTheme.bodyLarge?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  )
                else
                  Row(
                    children: <Widget>[
                      const Text('人数上限（含自己）'),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButtonFormField<int>(
                          initialValue: _maxPlayers,
                          isDense: true,
                          items: List<DropdownMenuItem<int>>.generate(15, (
                            int i,
                          ) {
                            final int n = i + 2;
                            return DropdownMenuItem<int>(
                              value: n,
                              child: Text('$n 人'),
                            );
                          }),
                          onChanged: disabled
                              ? null
                              : (int? value) {
                                  if (value != null) {
                                    setState(() => _maxPlayers = value);
                                  }
                                },
                        ),
                      ),
                    ],
                  ),
                const SizedBox(height: 12),
                // 联机监听端口：默认带这款游戏的绑定端口，也可在弹窗里临时改其它端口再建房。
                TextField(
                  controller: _portController,
                  enabled: !disabled,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '监听端口',
                    helperText: '范围 1024～65535；默认带这款游戏绑定的端口，改这里只影响本次建房',
                    prefixIcon: Icon(Icons.settings_ethernet),
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: disabled
                      ? null
                      : () => _runAction(() async {
                          final int p =
                              int.tryParse(_portController.text.trim()) ?? -1;
                          await _manager.createRoom(
                            maxPlayers: _maxPlayers,
                            playerName: _nameController.text,
                            fixedListenPort: p,
                          );
                        }),
                  icon: const Icon(Icons.add_home_outlined),
                  label: const Text('创建房间'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          elevation: 0,
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '我是玩家 · 加入房间',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: disabled ? null : _pasteInvite,
                      icon: const Icon(Icons.content_paste, size: 18),
                      label: const Text('粘贴邀请'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _targetController,
                  enabled: !disabled,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '房主地址或完整邀请文本',
                    hintText: '如 192.168.1.8:38888 或粘贴 mingyplan://...',
                    prefixIcon: Icon(Icons.link),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _codeController,
                  enabled: !disabled,
                  keyboardType: TextInputType.number,
                  maxLength: 4,
                  decoration: const InputDecoration(
                    labelText: '4 位房间码（粘贴邀请时可自动填入）',
                    counterText: '',
                    prefixIcon: Icon(Icons.pin_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: disabled
                      ? null
                      : () => _runAction(() async {
                          await _manager.joinRoom(
                            _targetController.text,
                            _codeController.text,
                            playerName: _nameController.text,
                          );
                        }),
                  icon: const Icon(Icons.login),
                  label: const Text('加入房间'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInRoom(Map<String, Object?> state, ThemeData theme) {
    final bool isHost = state['isHost'] == true;
    final int mySeat = state['mySeat'] as int;
    final List<Object?> players = state['players'] as List<Object?>;
    final String address = (state['address'] as String?) ?? '';
    final String inviteText = (state['inviteText'] as String?) ?? '';
    final String roomCode = (state['roomCode'] as String?) ?? '';

    bool myReady = false;
    for (final Object? p in players) {
      if (p is Map && p['seat'] == mySeat) myReady = p['ready'] == true;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Card(
          elevation: 0,
          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  isHost ? '本机是房主 · 房间已开启' : '已加入房间',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                SelectableText.rich(
                  TextSpan(
                    children: <InlineSpan>[
                      const TextSpan(text: '房间码：'),
                      TextSpan(
                        text: roomCode,
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 20,
                          letterSpacing: 3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                SelectableText('地址：$address'),
                if (isHost) ...<Widget>[
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '朋友连同一个 Wi-Fi 或你的热点后，填上方地址加入（Android 17+ 弹出「本地网络」权限时请点允许）。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      TextButton.icon(
                        onPressed: () async {
                          await _manager.refreshHostNetworks();
                          if (mounted) setState(() {});
                        },
                        icon: const Icon(Icons.refresh, size: 16),
                        label: const Text('刷新网卡', style: TextStyle(fontSize: 12)),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                      ),
                    ],
                  ),
                  if (_manager.candidateOptions.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _manager.candidateOptions.map((
                        LanAddressOption option,
                      ) {
                        final bool selected = address.startsWith(
                          '${option.ip}:',
                        );
                        return ChoiceChip(
                          label: Text(
                            '${option.label} ${option.ip}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          selected: selected,
                          onSelected: (_) =>
                              _manager.switchHostAddressIp(option.ip),
                        );
                      }).toList(),
                    ),
                  ],
                  if (_manager.candidateOptions.isNotEmpty &&
                      _manager.candidateOptions.every(
                        (LanAddressOption o) => o.isLanFallback,
                      )) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      '未识别到热点/Wi-Fi 网卡，上面是移动网络地址，直连大概率不通。请确认热点已打开后点「刷新网卡」。',
                      style: TextStyle(
                        fontSize: 12,
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ],
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: inviteText),
                        );
                        _toast('邀请文本已复制，可发给同一 Wi-Fi 下的朋友');
                      },
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('复制邀请文本'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _runAction(() async {
                        await _manager.setReady(!myReady);
                      }),
                      icon: Icon(
                        myReady
                            ? Icons.check_circle
                            : Icons.radio_button_unchecked,
                        size: 18,
                      ),
                      label: Text(myReady ? '取消准备' : '我准备好了'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _showRenameDialog(theme),
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      label: const Text('改昵称'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            Text(
              '成员列表（${players.length}/${state['maxPlayers']}）',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const Spacer(),
            Text(
              'seat 0 为房主',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.hintColor,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        for (final Object? item in players)
          if (item is Map)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              leading: CircleAvatar(
                radius: 16,
                child: Text(
                  '${item['seat']}',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              title: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      '${item['name']}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (item['isMe'] == true)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: _Tag(text: '我', color: theme.colorScheme.primary),
                    ),
                  if (item['isHost'] == true)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: _Tag(text: '房主', color: Colors.orange),
                    ),
                ],
              ),
              subtitle: Text(item['ready'] == true ? '已准备' : '未准备'),
              trailing: isHost && item['seat'] != 0
                  ? IconButton(
                      tooltip: '移出该玩家',
                      onPressed: _busy
                          ? null
                          : () => _runAction(() async {
                              await _manager.kick(item['seat'] as int);
                            }),
                      icon: Icon(
                        Icons.person_remove_outlined,
                        color: theme.colorScheme.error,
                        size: 20,
                      ),
                    )
                  : null,
            ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            foregroundColor: theme.colorScheme.error,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
          onPressed: _busy
              ? null
              : () => _confirmLeave(isHost && players.length > 1),
          icon: const Icon(Icons.logout),
          label: Text(isHost ? '解散房间并离开' : '离开房间'),
        ),
      ],
    );
  }

  Future<void> _showRenameDialog(ThemeData theme) async {
    final int mySeat = _manager.getState()['mySeat'] as int;
    for (final _LanMemberView p in _readPlayerViews()) {
      if (p.seat == mySeat) _renameController.text = p.name;
    }
    final String? result = await showDialog<String>(
      context: context,
      useRootNavigator: true,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('修改昵称'),
          content: TextField(
            controller: _renameController,
            autofocus: true,
            maxLength: 16,
            decoration: const InputDecoration(hintText: '1～16 个字符'),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(
                dialogContext,
              ).pop(_renameController.text.trim()),
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
    if (result == null || result.isEmpty) return;
    await _runAction(() async {
      await _manager.setPlayerName(result);
    });
  }

  List<_LanMemberView> _readPlayerViews() {
    final List<Object?> raw =
        _manager.getState()['players'] as List<Object?>;
    return raw
        .whereType<Map>()
        .map(
          (Map<Object?, Object?> m) => _LanMemberView(
            seat: (m['seat'] as num?)?.toInt() ?? 0,
            name: '${m['name'] ?? ''}',
          ),
        )
        .toList();
  }

  Future<void> _confirmLeave(bool needConfirm) async {
    if (needConfirm) {
      final bool? ok = await showDialog<bool>(
        context: context,
        useRootNavigator: true,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('解散房间？'),
          content: const Text('你是房主，离开后房间里的其他玩家都会断开连接。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('解散并离开'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _runAction(() async {
      await _manager.leaveRoom();
    });
  }
}

class _LanMemberView {
  const _LanMemberView({required this.seat, required this.name});
  final int seat;
  final String name;
}

class _Tag extends StatelessWidget {
  const _Tag({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 11, color: color),
      ),
    );
  }
}
