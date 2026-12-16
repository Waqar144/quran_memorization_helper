import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';

class SearchDialogResult {
  final String term;
  final bool wholeWord;
  final bool voiceSearch;

  SearchDialogResult({
    required this.term,
    required this.wholeWord,
    this.voiceSearch = false,
  });
}

class SearchDialog extends StatefulWidget {
  const SearchDialog({super.key});

  @override
  State<SearchDialog> createState() => _SearchDialogState();
}

class _SearchDialogState extends State<SearchDialog> {
  String _searchInput = '';
  bool _matchWholeWord = false;

  void _submit(String value) {
    Navigator.pop(
      context,
      SearchDialogResult(term: value, wholeWord: _matchWholeWord),
    );
  }

  void _openVoiceSearch() {
    Navigator.pop(
      context,
      SearchDialogResult(term: '', wholeWord: false, voiceSearch: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Search'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            autofocus: true,
            decoration: InputDecoration(
              hintText: 'Enter search term...',
              suffixIcon:
                  Recitation.isSupported
                      ? IconButton(
                        tooltip: 'Voice search',
                        icon: const Icon(Icons.mic),
                        onPressed: _openVoiceSearch,
                      )
                      : null,
            ),
            onChanged: (value) => _searchInput = value,
            onSubmitted: _submit,
          ),
          const SizedBox(height: 8),
          ListTileTheme(
            child: CheckboxListTile(
              title: const Text('Match whole word'),
              value: _matchWholeWord,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              onChanged: (bool? value) {
                setState(() {
                  _matchWholeWord = value ?? false;
                });
              },
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => _submit(_searchInput),
          child: const Text('Search'),
        ),
      ],
    );
  }
}
