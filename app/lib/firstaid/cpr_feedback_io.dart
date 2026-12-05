import 'package:cache_search/diagnostics.dart';

import 'cpr_feedback.dart';
import 'cpr_metronome.dart';

CprFeedback createCprFeedback({DiagnosticRecorderGetter? diagnostics}) =>
    ChannelCprFeedback(diagnostics: diagnostics);
