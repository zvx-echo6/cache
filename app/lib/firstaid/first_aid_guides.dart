import 'package:flutter/material.dart';

import '../net/web_link.dart';
import '../theme.dart';
import 'emergency_number.dart';
import 'first_aid_layout.dart';

class FirstAidGuide {
  const FirstAidGuide(
    this.title,
    this.subtitle,
    this.emergency,
    this.signs,
    this.actions,
    this.source,
    this.url, {
    this.isEmergency = true,
    this.actionsHeading = 'What to do',
    this.numberedActions = true,
    this.chokingAudience,
    this.firstActionInSummary = false,
    this.linkedTool,
    this.signsFirstOnPhone = false,
  });

  final String title, subtitle, emergency;
  final List<String> signs, actions;
  final String source, url;
  final bool isEmergency, numberedActions;
  final String actionsHeading;
  final String? chokingAudience;
  final bool firstActionInSummary;

  /// The tool this guide leads on to (`kLinkedToolCpr`), shown as a button in the guide's bottom bar; null for none.
  final String? linkedTool;

  /// On a phone the signs come above the steps (choking, stroke: you must recognise it first); otherwise below them.
  final bool signsFirstOnPhone;
}

/// The linked tool that opens the CPR metronome.
const String kLinkedToolCpr = 'cpr';

/// The order guides are listed in on the First aid home, at every size. The kit is not an emergency guide; it sits under "Prepare and record".
const List<String> kFirstAidHomeOrder = [
  'Choking: adults and children',
  'Choking: infants',
  'Severe bleeding',
  'Stroke',
  'Heart attack',
  'Heat illness',
  'Poisoning',
];

/// The emergency guides in home order.
List<FirstAidGuide> firstAidHomeGuides() => [
  for (final title in kFirstAidHomeOrder) firstAidGuides.singleWhere((g) => g.title == title),
];

/// Matches the same built-in titles, symptoms and actions in Home and in First aid.
Iterable<FirstAidGuide> findFirstAidGuides(String query) {
  final words = query.trim().toLowerCase().split(RegExp(r'\s+'));
  return firstAidGuides.where((guide) {
    final text = [guide.title, guide.subtitle, guide.emergency, ...guide.signs, ...guide.actions].join(' ').toLowerCase();
    return words.every(text.contains);
  });
}

const firstAidGuides = <FirstAidGuide>[
  FirstAidGuide(
    'Severe bleeding',
    'Stop the bleeding',
    'Call emergency services for bleeding that is severe or will not stop.',
    [],
    [
      'Press firmly on the wound with clean cloth or gauze.',
      'Keep pressing until the bleeding stops or help arrives.',
      'Add more cloth or gauze on top if blood soaks through. Do not remove the first layer.',
      'Do not remove an object stuck in the wound. Press around it.',
    ],
    'MedlinePlus, National Library of Medicine, First Aid',
    'https://medlineplus.gov/firstaid.html',
  ),
  FirstAidGuide(
    'Stroke',
    'Act F.A.S.T.',
    'Call emergency services immediately if any stroke sign appears suddenly.',
    [
      'Face: Ask the person to smile. Does one side droop?',
      'Arms: Ask the person to raise both arms. Does one drift down?',
      'Speech: Ask for a simple phrase. Is speech slurred or strange?',
      'Other sudden signs include numbness or weakness, confusion, trouble seeing or walking, loss of balance, or a severe headache.',
    ],
    [
      'Call emergency services right away.',
      'Note when the symptoms first appeared.',
      'Use an ambulance. Do not have the person drive.',
      'Call even if the symptoms go away after a few minutes.',
    ],
    'National Institute of Neurological Disorders and Stroke, Signs and Symptoms',
    'https://www.ninds.nih.gov/health-information/stroke/signs-and-symptoms',
    firstActionInSummary: true,
    signsFirstOnPhone: true,
  ),
  FirstAidGuide(
    'Heart attack',
    'Signs and what to do',
    'Call emergency services immediately. Do not drive to the hospital.',
    [
      'Chest pain or discomfort that may last more than a few minutes or go away and return.',
      'Pain or discomfort in one or both arms, the back, shoulders, neck, jaw, or upper stomach.',
      'Shortness of breath, with or without chest discomfort.',
      'Unusual tiredness, nausea or vomiting, dizziness, or sweating.',
    ],
    [
      'Call emergency services immediately, even if you are not sure.',
      'Follow the emergency operator\'s instructions.',
      'Use an ambulance. Do not drive yourself or have someone else drive you.',
    ],
    'National Heart, Lung, and Blood Institute, Heart Attack Symptoms',
    'https://www.nhlbi.nih.gov/health/heart-attack/symptoms',
    linkedTool: kLinkedToolCpr,
  ),
  FirstAidGuide(
    'Heat illness',
    'Heat exhaustion and heat stroke',
    'Heat stroke is an emergency: Call emergency services for confusion, fainting, strange behavior, dry flushed skin, or a body temperature above 104 F (40 C).',
    [
      'Heat exhaustion: Thirst, dizziness, weakness, poor coordination, nausea, heavy sweating, cold clammy skin, or a rapid pulse.',
    ],
    [
      'Move to a cool place and rest.',
      'Give water or an electrolyte drink if the person can drink safely.',
      'Use cool wet cloths, a cool bath or shower, and fans to lower body temperature.',
      'Get medical care if the person does not improve soon. Call emergency services for signs of heat stroke.',
    ],
    'National Institute on Aging, Hot Weather Safety for Older Adults',
    'https://www.nia.nih.gov/health/safety/hot-weather-safety-older-adults',
  ),
  FirstAidGuide(
    'Poisoning',
    'Get the right help',
    'Call emergency services if the person is unconscious, having trouble breathing, or having seizures.',
    [],
    [
      'In the United States, call Poison Help at 1-800-222-1222.',
      'Do not make the person vomit unless Poison Help or a health professional tells you to.',
      'Follow the instructions from Poison Help or emergency services.',
      'Keep the container or substance information available if it is safe to do so.',
    ],
    'MedlinePlus, National Library of Medicine, Poisoning',
    'https://medlineplus.gov/poisoning.html',
  ),
  FirstAidGuide(
    "Choking: adults and children",
    "Age 1 year and older",
    "For severe choking, call emergency services and begin first aid. These steps are for people age 1 year and older. Infants need different care.",
    [
      "Severe choking: Unable to speak or breathe, or a weak or silent cough.",
      "If the person can cough strongly, encourage coughing and watch closely. Do not give back blows or thrusts while the cough is effective.",
    ],
    [
      "Have someone call emergency services. If alone with a phone, use speakerphone and follow the dispatcher while helping.",
      "Lean the person forward, supporting the chest. Give 5 separate back blows with the heel of your hand between the shoulder blades.",
      "Give 5 abdominal thrusts: Stand behind them, put a fist just above the navel and below the breastbone, grasp it with your other hand, and pull inward and upward.",
      "Use chest thrusts instead of abdominal thrusts if the person is pregnant or you cannot reach around their abdomen.",
      "Alternate 5 back blows and 5 thrusts until the blockage clears or the person becomes unresponsive. Stop if normal breathing or effective coughing returns.",
      "If unresponsive, lower them to a firm, flat surface and start CPR, beginning with compressions. Follow dispatcher instructions. When opening the airway for breaths, remove an object only if you can see it. Never sweep blindly with your fingers.",
    ],
    "American Red Cross, Adult and Child Choking; American Heart Association, 2025 guidance",
    "https://www.redcross.org/take-a-class/resources/learn-first-aid/adult-child-choking",
    chokingAudience: "Adults and children",
    linkedTool: kLinkedToolCpr,
    signsFirstOnPhone: true,
  ),
  FirstAidGuide(
    "Choking: infants",
    "Younger than 1 year",
    "Severe choking in an infant is an emergency. Call emergency services. Never use abdominal thrusts on an infant.",
    [
      "Severe choking: Unable to cry or breathe, or a weak or silent cough.",
      "If the infant coughs effectively or makes sounds, allow coughing and watch closely for worsening.",
    ],
    [
      "Have someone call emergency services. If alone with a phone, use speakerphone and follow the dispatcher while helping.",
      "Support the head and neck. Hold the infant face down along your forearm, resting your arm on your thigh, with the head lower than the chest.",
      "Give 5 separate back blows with the heel of your hand between the shoulder blades.",
      "Supporting the head and neck, turn the infant face up with the head still lower than the chest. Use the heel of one hand on the breastbone to give 5 chest thrusts.",
      "Repeat 5 back blows and 5 chest thrusts until the blockage clears or the infant becomes unresponsive. Stop if normal breathing or effective coughing returns.",
      "If unresponsive, place the infant on a firm, flat surface and start infant CPR, beginning with compressions. Follow dispatcher instructions. When opening the airway for breaths, remove an object only if visible. Never sweep blindly with your fingers.",
    ],
    "American Heart Association, 2025 Pediatric Basic Life Support, Foreign-Body Airway Obstruction",
    "https://cpr.heart.org/en/resuscitation-science/cpr-and-ecc-guidelines/pediatric-basic-life-support",
    chokingAudience: "Infants",
    linkedTool: kLinkedToolCpr,
    signsFirstOnPhone: true,
  ),
  FirstAidGuide(
    "First-aid kit",
    "A starter list to tailor",
    "Start with basic supplies, then tailor the kit to the people, activities and places it needs to cover. This is a preparation guide, not a complete kit for every situation.",
    [],
    [
      "Dressings: Adhesive bandages in useful sizes, sterile gauze pads and medical tape.",
      "Cleaning and protection: Antiseptic wipes and disposable non-latex gloves.",
      "Tools: Scissors, tweezers and an easy-to-read digital thermometer.",
      "Reference: First-aid instructions and emergency contact information. Take a first-aid and CPR course so you can use supplies confidently.",
      "Personal needs: Consider the ages, allergies, medical conditions and accessibility needs of the people using the kit. Include prescribed emergency medicines or medical devices as advised by their clinician; follow labels and storage instructions.",
      "Activity and location: Adapt quantities and supplies for home, car, work, travel or outdoor use. Consider how many people are involved, likely injuries, trip length and distance from medical help.",
      "Storage and upkeep: Keep supplies together and easy for intended users to find, while protecting medicines and sharp items from children. Check expiry dates and packaging; replace used, expired or damaged supplies.",
    ],
    "MedlinePlus, National Library of Medicine, First Aid; CDC, Personal Needs",
    "https://medlineplus.gov/firstaid.html",
    isEmergency: false,
    actionsHeading: "Starter supplies and tailoring",
    numberedActions: false,
  ),
];

class FirstAidGuideScreen extends StatefulWidget {
  const FirstAidGuideScreen({
    super.key,
    required this.guide,
    this.canCall,
    this.openDialer,
    this.onStartCpr,
  });
  final FirstAidGuide guide;
  final bool? canCall;
  final Future<bool> Function()? openDialer;

  /// Opens the CPR metronome (for a guide whose [FirstAidGuide.linkedTool] is CPR).
  final VoidCallback? onStartCpr;

  @override
  State<FirstAidGuideScreen> createState() => _FirstAidGuideScreenState();
}

class _FirstAidGuideScreenState extends State<FirstAidGuideScreen> {
  bool get _canCall => widget.canCall ?? emergencyDialerAvailable;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final guide = widget.guide;
    final linksCpr = guide.linkedTool == kLinkedToolCpr && widget.onStartCpr != null;
    return Scaffold(
      appBar: AppBar(title: Text(guide.title)),
      bottomNavigationBar: FirstAidBottomBar(child: _bar(context, linksCpr)),
      body: FirstAidFrame(desktopMaxWidth: 1100, builder: (context, split) {
        final body = Theme.of(context).textTheme.bodyLarge?.copyWith(
          color: k.text, fontSize: split ? 20 : 16, height: 1.45,
        );
        final alert = guide.isEmergency ? k.emergency : k.accent;
        final actions = guide.actions.skip(split && guide.firstActionInSummary ? 1 : 0).toList();
        final signs = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _heading(context, 'Signs'),
          for (final sign in guide.signs)
            Padding(padding: const EdgeInsets.only(bottom: 14), child: Text(sign, style: body)),
        ]);
        final numberStyle = body?.copyWith(color: k.accent, fontWeight: FontWeight.bold, fontSize: split ? 22 : 18);
        final steps = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _heading(context, guide.actionsHeading),
          for (final (i, action) in actions.indexed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: MergeSemantics(child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(
                  width: split ? 40 : 30,
                  child: Text(guide.numberedActions ? '${i + 1}.' : '•', key: ValueKey('guide-step-number-$i'), style: numberStyle),
                ),
                Expanded(child: Text(action, style: body)),
              ])),
            ),
        ]);
        return SingleChildScrollView(
          padding: split ? const EdgeInsets.only(bottom: 16) : const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              decoration: BoxDecoration(
                border: Border(left: BorderSide(width: 4, color: alert)),
                color: alert.withValues(alpha: .08),
              ),
              padding: EdgeInsets.all(split ? 24 : 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(guide.emergency, style: body?.copyWith(
                  fontSize: split ? 25 : 17, fontWeight: FontWeight.w700,
                )),
                if (guide.isEmergency) ...[
                  const SizedBox(height: 10),
                  EmergencyNumberLine(canCall: _canCall),
                ],
              ]),
            ),
            if (guide.isEmergency && _canCall)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: FilledButton.icon(
                    key: const ValueKey('guide-call'),
                    style: FilledButton.styleFrom(backgroundColor: k.emergency, foregroundColor: Colors.white),
                    onPressed: () => dialEmergency(context, widget.openDialer), icon: const Icon(Icons.call),
                    label: const Text('Call emergency services'),
                  ),
                ),
              ),
            if (split)
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(flex: 3, child: steps),
                const SizedBox(width: 48),
                Expanded(flex: 2, child: guide.signs.isNotEmpty ? signs : const SizedBox.shrink()),
              ])
            else ...[
              if (guide.signs.isNotEmpty && guide.signsFirstOnPhone) signs,
              steps,
              if (guide.signs.isNotEmpty && !guide.signsFirstOnPhone) signs,
            ],
          ]),
        );
      }),
    );
  }

  Widget _bar(BuildContext context, bool linksCpr) {
    final source = _GuideSource(guide: widget.guide);
    if (!linksCpr) return Align(alignment: Alignment.centerLeft, heightFactor: 1, child: source);
    final button = SizedBox(
      height: 52,
      child: FilledButton.icon(
        key: const ValueKey('guide-start-cpr'),
        onPressed: widget.onStartCpr,
        icon: const Icon(Icons.monitor_heart_outlined),
        label: const Text('Start CPR', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
      ),
    );
    if (MediaQuery.sizeOf(context).width >= 600) {
      return Row(children: [Expanded(child: source), const SizedBox(width: 16), button]);
    }
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [button, source]);
  }

  Widget _heading(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 10),
    child: Text(text, style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold)),
  );
}

class _GuideSource extends StatelessWidget {
  const _GuideSource({required this.guide});
  final FirstAidGuide guide;

  @override
  Widget build(BuildContext context) => InkWell(
    key: const ValueKey('guide-source'),
    onTap: () => openWebLink(context, guide.url),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Text(
        'Source: ${guide.source}',
        style: TextStyle(fontSize: 13, color: context.t.secondary),
      ),
    ),
  );
}
