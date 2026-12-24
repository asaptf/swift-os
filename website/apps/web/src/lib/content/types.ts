/* Content shapes shared by the SvelteKit pages. These map onto the Strapi
 * content types (apps/cms) and onto the bundled defaults used as fallback. */

/** A titled paragraph: rows of a list, limitations, SwiftCube features. */
export interface Fact {
	title: string;
	bodyHtml: string;
}

export interface StatusItem {
	label: string;
	state: 'works' | 'active' | 'out';
}

export interface Home {
	title: string;
	leadHtml: string;
	hostedHeading: string;
	hostedLead: string;
	featuresHeading: string;
	featuresLead: string;
	features: Fact[];
	statusHeading: string;
	statusLead: string;
	statusItems: StatusItem[];
}

export interface Capability {
	name: string;
	detail: string; // html
	command: string; // make target that checks it
}

export interface RoadmapItem {
	phase: 'done' | 'active' | 'planned';
	label: string; // may contain inline <code>
}

export interface StatusPage {
	heading: string;
	lead: string; // html
	capabilities: Capability[];
	roadmap: RoadmapItem[];
	limitations: Fact[];
	nonGoals: Fact[];
}

export interface QuickstartStep {
	title: string;
	bodyHtml?: string;
	command?: string; // terminal block (highlighted by pattern)
	commandTitle?: string;
	expected?: string; // expected-output terminal block
	expectedTitle?: string;
	callout?: { type: 'note' | 'tip' | 'warn'; html: string };
}

export interface QuickstartTrack {
	key: string;
	label: string;
	steps?: QuickstartStep[];
	noteHtml?: string; // simple tracks: a callout + a single command
	command?: string;
	commandTitle?: string;
	calloutType?: 'note' | 'tip' | 'warn';
	footWarnHtml?: string;
}

export interface QuickstartPage {
	heading: string;
	leadHtml: string;
	needHtml: string;
	tracks: QuickstartTrack[];
}

export interface GlossaryTerm {
	key: string;
	definition: string;
}

export interface Article {
	slug: string;
	title: string;
	excerpt: string;
	bodyHtml?: string;
	bodyMarkdown?: string;
	publishedAt?: string;
	readingMinutes?: number;
}

export interface Faq {
	question: string;
	answerHtml: string;
	category?: string;
}

/* ---- SwiftCube page ---- */

export interface SwiftcubeComponent {
	name: string; // sctl, sctld, cubestore, slet
	what: string; // html
	k8s: string; // Kubernetes analogue
}

export interface SwiftcubeMilestone {
	id: string; // SC0 … SC9
	text: string;
}

export interface SwiftcubePage {
	title: string;
	leadHtml: string;
	stateHtml: string; // what is and is not built, shown under the lead
	coreHeading: string;
	coreProseHtml: string;
	cellParts: Fact[];
	archHeading: string;
	archSubHtml: string;
	lifecycle: Fact[];
	lifecycleFootHtml: string;
	componentsHeading: string;
	components: SwiftcubeComponent[];
	manifestHeading: string;
	manifestLead: string;
	manifestYaml: string;
	applyCmd: string;
	applyOut: string;
	readCmd: string;
	readOut: string;
	featuresHeading: string;
	features: Fact[];
	milestonesHeading: string;
	milestonesLead: string;
	milestones: SwiftcubeMilestone[];
}
