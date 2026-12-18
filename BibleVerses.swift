import AppKit
import SwiftUI

/// The lock-screen card's hidden verse: hold the cover for 5 seconds and it turns over like a
/// card, showing a random Bible verse on its back. Spanish Macs get the Reina-Valera 1960,
/// every other language the King James Version. Shared by the app and the screen saver (the
/// saver never shows it: its card has no controls, and any input ends the saver).
nonisolated struct BibleVerse: Equatable, Sendable {
    let reference: String
    let text: String
    let translation: String

    /// Seconds the verse stays up before the card turns back by itself.
    var readingTime: Double { max(10, min(24, 4 + Double(text.count) * 0.055)) }
}

nonisolated enum BibleVerses {
    /// Spanish when Spanish is among the Mac's languages (the user's Mac runs English first,
    /// Spanish second, and wants Spanish), English otherwise.
    static var usesSpanish: Bool {
        Locale.preferredLanguages.contains { $0.lowercased().hasPrefix("es") }
    }

    private static let lastShownKey = "bibleVerseLastIndex"

    /// A random verse, never the same one twice in a row.
    static func random() -> BibleVerse {
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: lastShownKey) as? Int
        var index = Int.random(in: 0..<all.count)
        if index == last { index = (index + 1 + Int.random(in: 0..<(all.count - 1))) % all.count }
        defaults.set(index, forKey: lastShownKey)
        return verse(at: index)
    }

    static func verse(at index: Int) -> BibleVerse {
        let e = all[index]
        return usesSpanish
            ? BibleVerse(reference: "\(e.bookES) \(e.place)", text: e.es, translation: "RVR1960")
            : BibleVerse(reference: "\(e.bookEN) \(e.place)", text: e.en, translation: "KJV")
    }

    static var count: Int { all.count }

    private struct Entry {
        let bookES: String
        let bookEN: String
        let place: String
        let es: String
        let en: String
    }

    private static func v(_ bookES: String, _ bookEN: String, _ place: String,
                          _ es: String, _ en: String) -> Entry {
        Entry(bookES: bookES, bookEN: bookEN, place: place, es: es, en: en)
    }

    private static let all: [Entry] = [
        v("Juan", "John", "3:16",
          "Porque de tal manera amó Dios al mundo, que ha dado a su Hijo unigénito, para que todo aquel que en él cree, no se pierda, mas tenga vida eterna.",
          "For God so loved the world, that he gave his only begotten Son, that whosoever believeth in him should not perish, but have everlasting life."),
        v("Salmos", "Psalm", "23:1",
          "Jehová es mi pastor; nada me faltará.",
          "The LORD is my shepherd; I shall not want."),
        v("Filipenses", "Philippians", "4:13",
          "Todo lo puedo en Cristo que me fortalece.",
          "I can do all things through Christ which strengtheneth me."),
        v("Jeremías", "Jeremiah", "29:11",
          "Porque yo sé los pensamientos que tengo acerca de vosotros, dice Jehová, pensamientos de paz, y no de mal, para daros el fin que esperáis.",
          "For I know the thoughts that I think toward you, saith the LORD, thoughts of peace, and not of evil, to give you an expected end."),
        v("Proverbios", "Proverbs", "3:5-6",
          "Fíate de Jehová de todo tu corazón, y no te apoyes en tu propia prudencia. Reconócelo en todos tus caminos, y él enderezará tus veredas.",
          "Trust in the LORD with all thine heart; and lean not unto thine own understanding. In all thy ways acknowledge him, and he shall direct thy paths."),
        v("Isaías", "Isaiah", "41:10",
          "No temas, porque yo estoy contigo; no desmayes, porque yo soy tu Dios que te esfuerzo; siempre te ayudaré, siempre te sustentaré con la diestra de mi justicia.",
          "Fear thou not; for I am with thee: be not dismayed; for I am thy God: I will strengthen thee; yea, I will help thee; yea, I will uphold thee with the right hand of my righteousness."),
        v("Romanos", "Romans", "8:28",
          "Y sabemos que a los que aman a Dios, todas las cosas les ayudan a bien, esto es, a los que conforme a su propósito son llamados.",
          "And we know that all things work together for good to them that love God, to them who are the called according to his purpose."),
        v("Josué", "Joshua", "1:9",
          "Mira que te mando que te esfuerces y seas valiente; no temas ni desmayes, porque Jehová tu Dios estará contigo en dondequiera que vayas.",
          "Have not I commanded thee? Be strong and of a good courage; be not afraid, neither be thou dismayed: for the LORD thy God is with thee whithersoever thou goest."),
        v("Mateo", "Matthew", "11:28",
          "Venid a mí todos los que estáis trabajados y cargados, y yo os haré descansar.",
          "Come unto me, all ye that labour and are heavy laden, and I will give you rest."),
        v("Salmos", "Psalm", "46:1",
          "Dios es nuestro amparo y fortaleza, nuestro pronto auxilio en las tribulaciones.",
          "God is our refuge and strength, a very present help in trouble."),
        v("Salmos", "Psalm", "46:10",
          "Estad quietos, y conoced que yo soy Dios; seré exaltado entre las naciones; enaltecido seré en la tierra.",
          "Be still, and know that I am God: I will be exalted among the heathen, I will be exalted in the earth."),
        v("Isaías", "Isaiah", "40:31",
          "Pero los que esperan a Jehová tendrán nuevas fuerzas; levantarán alas como las águilas; correrán, y no se cansarán; caminarán, y no se fatigarán.",
          "But they that wait upon the LORD shall renew their strength; they shall mount up with wings as eagles; they shall run, and not be weary; and they shall walk, and not faint."),
        v("Filipenses", "Philippians", "4:6-7",
          "Por nada estéis afanosos, sino sean conocidas vuestras peticiones delante de Dios en toda oración y ruego, con acción de gracias. Y la paz de Dios, que sobrepasa todo entendimiento, guardará vuestros corazones y vuestros pensamientos en Cristo Jesús.",
          "Be careful for nothing; but in every thing by prayer and supplication with thanksgiving let your requests be made known unto God. And the peace of God, which passeth all understanding, shall keep your hearts and minds through Christ Jesus."),
        v("Juan", "John", "14:6",
          "Jesús le dijo: Yo soy el camino, y la verdad, y la vida; nadie viene al Padre, sino por mí.",
          "Jesus saith unto him, I am the way, the truth, and the life: no man cometh unto the Father, but by me."),
        v("Juan", "John", "14:27",
          "La paz os dejo, mi paz os doy; yo no os la doy como el mundo la da. No se turbe vuestro corazón, ni tenga miedo.",
          "Peace I leave with you, my peace I give unto you: not as the world giveth, give I unto you. Let not your heart be troubled, neither let it be afraid."),
        v("1 Corintios", "1 Corinthians", "13:4",
          "El amor es sufrido, es benigno; el amor no tiene envidia, el amor no es jactancioso, no se envanece.",
          "Charity suffereth long, and is kind; charity envieth not; charity vaunteth not itself, is not puffed up."),
        v("1 Corintios", "1 Corinthians", "13:7",
          "Todo lo sufre, todo lo cree, todo lo espera, todo lo soporta.",
          "Beareth all things, believeth all things, hopeth all things, endureth all things."),
        v("1 Corintios", "1 Corinthians", "13:13",
          "Y ahora permanecen la fe, la esperanza y el amor, estos tres; pero el mayor de ellos es el amor.",
          "And now abideth faith, hope, charity, these three; but the greatest of these is charity."),
        v("Salmos", "Psalm", "119:105",
          "Lámpara es a mis pies tu palabra, y lumbrera a mi camino.",
          "Thy word is a lamp unto my feet, and a light unto my path."),
        v("Mateo", "Matthew", "6:33",
          "Mas buscad primeramente el reino de Dios y su justicia, y todas estas cosas os serán añadidas.",
          "But seek ye first the kingdom of God, and his righteousness; and all these things shall be added unto you."),
        v("Mateo", "Matthew", "6:34",
          "Así que, no os afanéis por el día de mañana, porque el día de mañana traerá su afán. Basta a cada día su propio mal.",
          "Take therefore no thought for the morrow: for the morrow shall take thought for the things of itself. Sufficient unto the day is the evil thereof."),
        v("Romanos", "Romans", "12:2",
          "No os conforméis a este siglo, sino transformaos por medio de la renovación de vuestro entendimiento, para que comprobéis cuál sea la buena voluntad de Dios, agradable y perfecta.",
          "And be not conformed to this world: but be ye transformed by the renewing of your mind, that ye may prove what is that good, and acceptable, and perfect, will of God."),
        v("2 Timoteo", "2 Timothy", "1:7",
          "Porque no nos ha dado Dios espíritu de cobardía, sino de poder, de amor y de dominio propio.",
          "For God hath not given us the spirit of fear; but of power, and of love, and of a sound mind."),
        v("Salmos", "Psalm", "27:1",
          "Jehová es mi luz y mi salvación; ¿de quién temeré? Jehová es la fortaleza de mi vida; ¿de quién he de atemorizarme?",
          "The LORD is my light and my salvation; whom shall I fear? the LORD is the strength of my life; of whom shall I be afraid?"),
        v("Salmos", "Psalm", "37:4",
          "Deléitate asimismo en Jehová, y él te concederá las peticiones de tu corazón.",
          "Delight thyself also in the LORD; and he shall give thee the desires of thine heart."),
        v("Salmos", "Psalm", "37:5",
          "Encomienda a Jehová tu camino, y confía en él; y él hará.",
          "Commit thy way unto the LORD; trust also in him; and he shall bring it to pass."),
        v("Lamentaciones", "Lamentations", "3:22-23",
          "Por la misericordia de Jehová no hemos sido consumidos, porque nunca decayeron sus misericordias. Nuevas son cada mañana; grande es tu fidelidad.",
          "It is of the LORD's mercies that we are not consumed, because his compassions fail not. They are new every morning: great is thy faithfulness."),
        v("Hebreos", "Hebrews", "11:1",
          "Es, pues, la fe la certeza de lo que se espera, la convicción de lo que no se ve.",
          "Now faith is the substance of things hoped for, the evidence of things not seen."),
        v("Hebreos", "Hebrews", "13:8",
          "Jesucristo es el mismo ayer, y hoy, y por los siglos.",
          "Jesus Christ the same yesterday, and to day, and for ever."),
        v("Gálatas", "Galatians", "5:22-23",
          "Mas el fruto del Espíritu es amor, gozo, paz, paciencia, benignidad, bondad, fe, mansedumbre, templanza; contra tales cosas no hay ley.",
          "But the fruit of the Spirit is love, joy, peace, longsuffering, gentleness, goodness, faith, meekness, temperance: against such there is no law."),
        v("Efesios", "Ephesians", "2:8",
          "Porque por gracia sois salvos por medio de la fe; y esto no de vosotros, pues es don de Dios.",
          "For by grace are ye saved through faith; and that not of yourselves: it is the gift of God."),
        v("Romanos", "Romans", "5:8",
          "Mas Dios muestra su amor para con nosotros, en que siendo aún pecadores, Cristo murió por nosotros.",
          "But God commendeth his love toward us, in that, while we were yet sinners, Christ died for us."),
        v("Romanos", "Romans", "8:31",
          "¿Qué, pues, diremos a esto? Si Dios es por nosotros, ¿quién contra nosotros?",
          "What shall we then say to these things? If God be for us, who can be against us?"),
        v("Romanos", "Romans", "8:38-39",
          "Por lo cual estoy seguro de que ni la muerte, ni la vida, ni ángeles, ni principados, ni potestades, ni lo presente, ni lo por venir, ni lo alto, ni lo profundo, ni ninguna otra cosa creada nos podrá separar del amor de Dios, que es en Cristo Jesús Señor nuestro.",
          "For I am persuaded, that neither death, nor life, nor angels, nor principalities, nor powers, nor things present, nor things to come, nor height, nor depth, nor any other creature, shall be able to separate us from the love of God, which is in Christ Jesus our Lord."),
        v("Romanos", "Romans", "15:13",
          "Y el Dios de esperanza os llene de todo gozo y paz en el creer, para que abundéis en esperanza por el poder del Espíritu Santo.",
          "Now the God of hope fill you with all joy and peace in believing, that ye may abound in hope, through the power of the Holy Ghost."),
        v("2 Corintios", "2 Corinthians", "5:17",
          "De modo que si alguno está en Cristo, nueva criatura es; las cosas viejas pasaron; he aquí todas son hechas nuevas.",
          "Therefore if any man be in Christ, he is a new creature: old things are passed away; behold, all things are become new."),
        v("2 Corintios", "2 Corinthians", "12:9",
          "Y me ha dicho: Bástate mi gracia; porque mi poder se perfecciona en la debilidad.",
          "And he said unto me, My grace is sufficient for thee: for my strength is made perfect in weakness."),
        v("Salmos", "Psalm", "34:8",
          "Gustad, y ved que es bueno Jehová; dichoso el hombre que confía en él.",
          "O taste and see that the LORD is good: blessed is the man that trusteth in him."),
        v("Salmos", "Psalm", "34:18",
          "Cercano está Jehová a los quebrantados de corazón; y salva a los contritos de espíritu.",
          "The LORD is nigh unto them that are of a broken heart; and saveth such as be of a contrite spirit."),
        v("Salmos", "Psalm", "121:1-2",
          "Alzaré mis ojos a los montes; ¿de dónde vendrá mi socorro? Mi socorro viene de Jehová, que hizo los cielos y la tierra.",
          "I will lift up mine eyes unto the hills, from whence cometh my help. My help cometh from the LORD, which made heaven and earth."),
        v("Salmos", "Psalm", "91:1",
          "El que habita al abrigo del Altísimo morará bajo la sombra del Omnipotente.",
          "He that dwelleth in the secret place of the most High shall abide under the shadow of the Almighty."),
        v("Salmos", "Psalm", "91:11",
          "Pues a sus ángeles mandará acerca de ti, que te guarden en todos tus caminos.",
          "For he shall give his angels charge over thee, to keep thee in all thy ways."),
        v("Salmos", "Psalm", "118:24",
          "Este es el día que hizo Jehová; nos gozaremos y alegraremos en él.",
          "This is the day which the LORD hath made; we will rejoice and be glad in it."),
        v("Salmos", "Psalm", "139:14",
          "Te alabaré; porque formidables, maravillosas son tus obras; estoy maravillado, y mi alma lo sabe muy bien.",
          "I will praise thee; for I am fearfully and wonderfully made: marvellous are thy works; and that my soul knoweth right well."),
        v("Salmos", "Psalm", "19:1",
          "Los cielos cuentan la gloria de Dios, y el firmamento anuncia la obra de sus manos.",
          "The heavens declare the glory of God; and the firmament sheweth his handywork."),
        v("Salmos", "Psalm", "8:3-4",
          "Cuando veo tus cielos, obra de tus dedos, la luna y las estrellas que tú formaste, digo: ¿Qué es el hombre, para que tengas de él memoria, y el hijo del hombre, para que lo visites?",
          "When I consider thy heavens, the work of thy fingers, the moon and the stars, which thou hast ordained; What is man, that thou art mindful of him? and the son of man, that thou visitest him?"),
        v("Salmos", "Psalm", "147:4",
          "Él cuenta el número de las estrellas; a todas ellas llama por sus nombres.",
          "He telleth the number of the stars; he calleth them all by their names."),
        v("Génesis", "Genesis", "1:1",
          "En el principio creó Dios los cielos y la tierra.",
          "In the beginning God created the heaven and the earth."),
        v("Salmos", "Psalm", "150:6",
          "Todo lo que respira alabe a JAH. Aleluya.",
          "Let every thing that hath breath praise the LORD. Praise ye the LORD."),
        v("Salmos", "Psalm", "100:1-2",
          "Cantad alegres a Dios, habitantes de toda la tierra. Servid a Jehová con alegría; venid ante su presencia con regocijo.",
          "Make a joyful noise unto the LORD, all ye lands. Serve the LORD with gladness: come before his presence with singing."),
        v("Salmos", "Psalm", "96:1",
          "Cantad a Jehová cántico nuevo; cantad a Jehová, toda la tierra.",
          "O sing unto the LORD a new song: sing unto the LORD, all the earth."),
        v("Salmos", "Psalm", "40:3",
          "Puso luego en mi boca cántico nuevo, alabanza a nuestro Dios. Verán esto muchos, y temerán, y confiarán en Jehová.",
          "And he hath put a new song in my mouth, even praise unto our God: many shall see it, and fear, and shall trust in the LORD."),
        v("Sofonías", "Zephaniah", "3:17",
          "Jehová está en medio de ti, poderoso, él salvará; se gozará sobre ti con alegría, callará de amor, se regocijará sobre ti con cánticos.",
          "The LORD thy God in the midst of thee is mighty; he will save, he will rejoice over thee with joy; he will rest in his love, he will joy over thee with singing."),
        v("Colosenses", "Colossians", "3:23",
          "Y todo lo que hagáis, hacedlo de corazón, como para el Señor y no para los hombres.",
          "And whatsoever ye do, do it heartily, as to the Lord, and not unto men."),
        v("Efesios", "Ephesians", "5:19",
          "Hablando entre vosotros con salmos, con himnos y cánticos espirituales, cantando y alabando al Señor en vuestros corazones.",
          "Speaking to yourselves in psalms and hymns and spiritual songs, singing and making melody in your heart to the Lord."),
        v("Proverbios", "Proverbs", "16:3",
          "Encomienda a Jehová tus obras, y tus pensamientos serán afirmados.",
          "Commit thy works unto the LORD, and thy thoughts shall be established."),
        v("Proverbios", "Proverbs", "16:9",
          "El corazón del hombre piensa su camino; mas Jehová endereza sus pasos.",
          "A man's heart deviseth his way: but the LORD directeth his steps."),
        v("Proverbios", "Proverbs", "4:23",
          "Sobre toda cosa guardada, guarda tu corazón; porque de él mana la vida.",
          "Keep thy heart with all diligence; for out of it are the issues of life."),
        v("Proverbios", "Proverbs", "17:22",
          "El corazón alegre constituye buen remedio; mas el espíritu triste seca los huesos.",
          "A merry heart doeth good like a medicine: but a broken spirit drieth the bones."),
        v("Proverbios", "Proverbs", "18:10",
          "Torre fuerte es el nombre de Jehová; a él correrá el justo, y será levantado.",
          "The name of the LORD is a strong tower: the righteous runneth into it, and is safe."),
        v("Proverbios", "Proverbs", "1:7",
          "El principio de la sabiduría es el temor de Jehová; los insensatos desprecian la sabiduría y la enseñanza.",
          "The fear of the LORD is the beginning of knowledge: but fools despise wisdom and instruction."),
        v("Proverbios", "Proverbs", "15:1",
          "La blanda respuesta quita la ira; mas la palabra áspera hace subir el furor.",
          "A soft answer turneth away wrath: but grievous words stir up anger."),
        v("Proverbios", "Proverbs", "27:17",
          "Hierro con hierro se aguza; y así el hombre aguza el rostro de su amigo.",
          "Iron sharpeneth iron; so a man sharpeneth the countenance of his friend."),
        v("Eclesiastés", "Ecclesiastes", "3:1",
          "Todo tiene su tiempo, y todo lo que se quiere debajo del cielo tiene su hora.",
          "To every thing there is a season, and a time to every purpose under the heaven."),
        v("Eclesiastés", "Ecclesiastes", "3:11",
          "Todo lo hizo hermoso en su tiempo; y ha puesto eternidad en el corazón de ellos, sin que alcance el hombre a entender la obra que ha hecho Dios desde el principio hasta el fin.",
          "He hath made every thing beautiful in his time: also he hath set the world in their heart, so that no man can find out the work that God maketh from the beginning to the end."),
        v("Isaías", "Isaiah", "26:3",
          "Tú guardarás en completa paz a aquel cuyo pensamiento en ti persevera; porque en ti ha confiado.",
          "Thou wilt keep him in perfect peace, whose mind is stayed on thee: because he trusteth in thee."),
        v("Isaías", "Isaiah", "43:2",
          "Cuando pases por las aguas, yo estaré contigo; y si por los ríos, no te anegarán. Cuando pases por el fuego, no te quemarás, ni la llama arderá en ti.",
          "When thou passest through the waters, I will be with thee; and through the rivers, they shall not overflow thee: when thou walkest through the fire, thou shalt not be burned; neither shall the flame kindle upon thee."),
        v("Isaías", "Isaiah", "55:8-9",
          "Porque mis pensamientos no son vuestros pensamientos, ni vuestros caminos mis caminos, dijo Jehová. Como son más altos los cielos que la tierra, así son mis caminos más altos que vuestros caminos, y mis pensamientos más que vuestros pensamientos.",
          "For my thoughts are not your thoughts, neither are your ways my ways, saith the LORD. For as the heavens are higher than the earth, so are my ways higher than your ways, and my thoughts than your thoughts."),
        v("Isaías", "Isaiah", "9:6",
          "Porque un niño nos es nacido, hijo nos es dado, y el principado sobre su hombro; y se llamará su nombre Admirable, Consejero, Dios Fuerte, Padre Eterno, Príncipe de Paz.",
          "For unto us a child is born, unto us a son is given: and the government shall be upon his shoulder: and his name shall be called Wonderful, Counsellor, The mighty God, The everlasting Father, The Prince of Peace."),
        v("Lucas", "Luke", "2:10-11",
          "Pero el ángel les dijo: No temáis; porque he aquí os doy nuevas de gran gozo, que será para todo el pueblo: que os ha nacido hoy, en la ciudad de David, un Salvador, que es CRISTO el Señor.",
          "And the angel said unto them, Fear not: for, behold, I bring you good tidings of great joy, which shall be to all people. For unto you is born this day in the city of David a Saviour, which is Christ the Lord."),
        v("Lucas", "Luke", "2:14",
          "¡Gloria a Dios en las alturas, y en la tierra paz, buena voluntad para con los hombres!",
          "Glory to God in the highest, and on earth peace, good will toward men."),
        v("Lucas", "Luke", "1:37",
          "Porque nada hay imposible para Dios.",
          "For with God nothing shall be impossible."),
        v("Mateo", "Matthew", "5:14",
          "Vosotros sois la luz del mundo; una ciudad asentada sobre un monte no se puede esconder.",
          "Ye are the light of the world. A city that is set on an hill cannot be hid."),
        v("Mateo", "Matthew", "5:16",
          "Así alumbre vuestra luz delante de los hombres, para que vean vuestras buenas obras, y glorifiquen a vuestro Padre que está en los cielos.",
          "Let your light so shine before men, that they may see your good works, and glorify your Father which is in heaven."),
        v("Mateo", "Matthew", "5:9",
          "Bienaventurados los pacificadores, porque ellos serán llamados hijos de Dios.",
          "Blessed are the peacemakers: for they shall be called the children of God."),
        v("Mateo", "Matthew", "7:7",
          "Pedid, y se os dará; buscad, y hallaréis; llamad, y se os abrirá.",
          "Ask, and it shall be given you; seek, and ye shall find; knock, and it shall be opened unto you."),
        v("Mateo", "Matthew", "19:26",
          "Y mirándolos Jesús, les dijo: Para los hombres esto es imposible; mas para Dios todo es posible.",
          "But Jesus beheld them, and said unto them, With men this is impossible; but with God all things are possible."),
        v("Mateo", "Matthew", "28:20",
          "Enseñándoles que guarden todas las cosas que os he mandado; y he aquí yo estoy con vosotros todos los días, hasta el fin del mundo. Amén.",
          "Teaching them to observe all things whatsoever I have commanded you: and, lo, I am with you alway, even unto the end of the world. Amen."),
        v("Mateo", "Matthew", "22:37-39",
          "Jesús le dijo: Amarás al Señor tu Dios con todo tu corazón, y con toda tu alma, y con toda tu mente. Este es el primero y grande mandamiento. Y el segundo es semejante: Amarás a tu prójimo como a ti mismo.",
          "Jesus said unto him, Thou shalt love the Lord thy God with all thy heart, and with all thy soul, and with all thy mind. This is the first and great commandment. And the second is like unto it, Thou shalt love thy neighbour as thyself."),
        v("Marcos", "Mark", "9:23",
          "Jesús le dijo: Si puedes creer, al que cree todo le es posible.",
          "Jesus said unto him, If thou canst believe, all things are possible to him that believeth."),
        v("Juan", "John", "1:5",
          "La luz en las tinieblas resplandece, y las tinieblas no prevalecieron contra ella.",
          "And the light shineth in darkness; and the darkness comprehended it not."),
        v("Juan", "John", "8:12",
          "Otra vez Jesús les habló, diciendo: Yo soy la luz del mundo; el que me sigue, no andará en tinieblas, sino que tendrá la luz de la vida.",
          "Then spake Jesus again unto them, saying, I am the light of the world: he that followeth me shall not walk in darkness, but shall have the light of life."),
        v("Juan", "John", "8:32",
          "Y conoceréis la verdad, y la verdad os hará libres.",
          "And ye shall know the truth, and the truth shall make you free."),
        v("Juan", "John", "10:10",
          "El ladrón no viene sino para hurtar y matar y destruir; yo he venido para que tengan vida, y para que la tengan en abundancia.",
          "The thief cometh not, but for to steal, and to kill, and to destroy: I am come that they might have life, and that they might have it more abundantly."),
        v("Juan", "John", "11:25",
          "Le dijo Jesús: Yo soy la resurrección y la vida; el que cree en mí, aunque esté muerto, vivirá.",
          "Jesus said unto her, I am the resurrection, and the life: he that believeth in me, though he were dead, yet shall he live."),
        v("Juan", "John", "15:5",
          "Yo soy la vid, vosotros los pámpanos; el que permanece en mí, y yo en él, éste lleva mucho fruto; porque separados de mí nada podéis hacer.",
          "I am the vine, ye are the branches: He that abideth in me, and I in him, the same bringeth forth much fruit: for without me ye can do nothing."),
        v("Juan", "John", "15:13",
          "Nadie tiene mayor amor que este, que uno ponga su vida por sus amigos.",
          "Greater love hath no man than this, that a man lay down his life for his friends."),
        v("Juan", "John", "16:33",
          "Estas cosas os he hablado para que en mí tengáis paz. En el mundo tendréis aflicción; pero confiad, yo he vencido al mundo.",
          "These things I have spoken unto you, that in me ye might have peace. In the world ye shall have tribulation: but be of good cheer; I have overcome the world."),
        v("1 Juan", "1 John", "4:8",
          "El que no ama, no ha conocido a Dios; porque Dios es amor.",
          "He that loveth not knoweth not God; for God is love."),
        v("1 Juan", "1 John", "4:18",
          "En el amor no hay temor, sino que el perfecto amor echa fuera el temor; porque el temor lleva en sí castigo. De donde el que teme, no ha sido perfeccionado en el amor.",
          "There is no fear in love; but perfect love casteth out fear: because fear hath torment. He that feareth is not made perfect in love."),
        v("1 Juan", "1 John", "4:19",
          "Nosotros le amamos a él, porque él nos amó primero.",
          "We love him, because he first loved us."),
        v("1 Juan", "1 John", "1:9",
          "Si confesamos nuestros pecados, él es fiel y justo para perdonar nuestros pecados, y limpiarnos de toda maldad.",
          "If we confess our sins, he is faithful and just to forgive us our sins, and to cleanse us from all unrighteousness."),
        v("1 Pedro", "1 Peter", "5:7",
          "Echando toda vuestra ansiedad sobre él, porque él tiene cuidado de vosotros.",
          "Casting all your care upon him; for he careth for you."),
        v("Santiago", "James", "1:5",
          "Y si alguno de vosotros tiene falta de sabiduría, pídala a Dios, el cual da a todos abundantemente y sin reproche, y le será dada.",
          "If any of you lack wisdom, let him ask of God, that giveth to all men liberally, and upbraideth not; and it shall be given him."),
        v("Santiago", "James", "1:17",
          "Toda buena dádiva y todo don perfecto desciende de lo alto, del Padre de las luces, en el cual no hay mudanza, ni sombra de variación.",
          "Every good gift and every perfect gift is from above, and cometh down from the Father of lights, with whom is no variableness, neither shadow of turning."),
        v("1 Tesalonicenses", "1 Thessalonians", "5:16-18",
          "Estad siempre gozosos. Orad sin cesar. Dad gracias en todo, porque esta es la voluntad de Dios para con vosotros en Cristo Jesús.",
          "Rejoice evermore. Pray without ceasing. In every thing give thanks: for this is the will of God in Christ Jesus concerning you."),
        v("Filipenses", "Philippians", "4:4",
          "Regocijaos en el Señor siempre. Otra vez digo: ¡Regocijaos!",
          "Rejoice in the Lord alway: and again I say, Rejoice."),
        v("Filipenses", "Philippians", "1:6",
          "Estando persuadido de esto, que el que comenzó en vosotros la buena obra, la perfeccionará hasta el día de Jesucristo.",
          "Being confident of this very thing, that he which hath begun a good work in you will perform it until the day of Jesus Christ."),
        v("Filipenses", "Philippians", "4:8",
          "Por lo demás, hermanos, todo lo que es verdadero, todo lo honesto, todo lo justo, todo lo puro, todo lo amable, todo lo que es de buen nombre; si hay virtud alguna, si algo digno de alabanza, en esto pensad.",
          "Finally, brethren, whatsoever things are true, whatsoever things are honest, whatsoever things are just, whatsoever things are pure, whatsoever things are lovely, whatsoever things are of good report; if there be any virtue, and if there be any praise, think on these things."),
        v("Filipenses", "Philippians", "4:19",
          "Mi Dios, pues, suplirá todo lo que os falta conforme a sus riquezas en gloria en Cristo Jesús.",
          "But my God shall supply all your need according to his riches in glory by Christ Jesus."),
        v("Efesios", "Ephesians", "4:32",
          "Antes sed benignos unos con otros, misericordiosos, perdonándoos unos a otros, como Dios también os perdonó a vosotros en Cristo.",
          "And be ye kind one to another, tenderhearted, forgiving one another, even as God for Christ's sake hath forgiven you."),
        v("Efesios", "Ephesians", "6:10",
          "Por lo demás, hermanos míos, fortaleceos en el Señor, y en el poder de su fuerza.",
          "Finally, my brethren, be strong in the Lord, and in the power of his might."),
        v("Gálatas", "Galatians", "6:9",
          "No nos cansemos, pues, de hacer bien; porque a su tiempo segaremos, si no desmayamos.",
          "And let us not be weary in well doing: for in due season we shall reap, if we faint not."),
        v("Gálatas", "Galatians", "2:20",
          "Con Cristo estoy juntamente crucificado, y ya no vivo yo, mas vive Cristo en mí; y lo que ahora vivo en la carne, lo vivo en la fe del Hijo de Dios, el cual me amó y se entregó a sí mismo por mí.",
          "I am crucified with Christ: nevertheless I live; yet not I, but Christ liveth in me: and the life which I now live in the flesh I live by the faith of the Son of God, who loved me, and gave himself for me."),
        v("Hebreos", "Hebrews", "4:16",
          "Acerquémonos, pues, confiadamente al trono de la gracia, para alcanzar misericordia y hallar gracia para el oportuno socorro.",
          "Let us therefore come boldly unto the throne of grace, that we may obtain mercy, and find grace to help in time of need."),
        v("Hebreos", "Hebrews", "13:5",
          "Sean vuestras costumbres sin avaricia, contentos con lo que tenéis ahora; porque él dijo: No te desampararé, ni te dejaré.",
          "Let your conversation be without covetousness; and be content with such things as ye have: for he hath said, I will never leave thee, nor forsake thee."),
        v("Deuteronomio", "Deuteronomy", "31:6",
          "Esforzaos y cobrad ánimo; no temáis, ni tengáis miedo de ellos, porque Jehová tu Dios es el que va contigo; no te dejará, ni te desamparará.",
          "Be strong and of a good courage, fear not, nor be afraid of them: for the LORD thy God, he it is that doth go with thee; he will not fail thee, nor forsake thee."),
        v("Números", "Numbers", "6:24-26",
          "Jehová te bendiga, y te guarde; Jehová haga resplandecer su rostro sobre ti, y tenga de ti misericordia; Jehová alce sobre ti su rostro, y ponga en ti paz.",
          "The LORD bless thee, and keep thee: The LORD make his face shine upon thee, and be gracious unto thee: The LORD lift up his countenance upon thee, and give thee peace."),
        v("Miqueas", "Micah", "6:8",
          "Oh hombre, él te ha declarado lo que es bueno, y qué pide Jehová de ti: solamente hacer justicia, y amar misericordia, y humillarte ante tu Dios.",
          "He hath shewed thee, O man, what is good; and what doth the LORD require of thee, but to do justly, and to love mercy, and to walk humbly with thy God?"),
        v("Nahúm", "Nahum", "1:7",
          "Jehová es bueno, fortaleza en el día de la angustia; y conoce a los que en él confían.",
          "The LORD is good, a strong hold in the day of trouble; and he knoweth them that trust in him."),
        v("Salmos", "Psalm", "16:11",
          "Me mostrarás la senda de la vida; en tu presencia hay plenitud de gozo; delicias a tu diestra para siempre.",
          "Thou wilt shew me the path of life: in thy presence is fulness of joy; at thy right hand there are pleasures for evermore."),
        v("Salmos", "Psalm", "30:5",
          "Porque un momento será su ira, pero su favor dura toda la vida. Por la noche durará el lloro, y a la mañana vendrá la alegría.",
          "For his anger endureth but a moment; in his favour is life: weeping may endure for a night, but joy cometh in the morning."),
        v("Salmos", "Psalm", "55:22",
          "Echa sobre Jehová tu carga, y él te sustentará; no dejará para siempre caído al justo.",
          "Cast thy burden upon the LORD, and he shall sustain thee: he shall never suffer the righteous to be moved."),
        v("Salmos", "Psalm", "56:3",
          "En el día que temo, yo en ti confío.",
          "What time I am afraid, I will trust in thee."),
        v("Salmos", "Psalm", "62:1",
          "En Dios solamente está acallada mi alma; de él viene mi salvación.",
          "Truly my soul waiteth upon God: from him cometh my salvation."),
        v("Salmos", "Psalm", "103:1-2",
          "Bendice, alma mía, a Jehová, y bendiga todo mi ser su santo nombre. Bendice, alma mía, a Jehová, y no olvides ninguno de sus beneficios.",
          "Bless the LORD, O my soul: and all that is within me, bless his holy name. Bless the LORD, O my soul, and forget not all his benefits."),
        v("Salmos", "Psalm", "4:8",
          "En paz me acostaré, y asimismo dormiré; porque solo tú, Jehová, me haces vivir confiado.",
          "I will both lay me down in peace, and sleep: for thou, LORD, only makest me dwell in safety."),
        v("Salmos", "Psalm", "32:8",
          "Te haré entender, y te enseñaré el camino en que debes andar; sobre ti fijaré mis ojos.",
          "I will instruct thee and teach thee in the way which thou shalt go: I will guide thee with mine eye."),
        v("Salmos", "Psalm", "51:10",
          "Crea en mí, oh Dios, un corazón limpio, y renueva un espíritu recto dentro de mí.",
          "Create in me a clean heart, O God; and renew a right spirit within me."),
        v("Salmos", "Psalm", "90:12",
          "Enséñanos de tal modo a contar nuestros días, que traigamos al corazón sabiduría.",
          "So teach us to number our days, that we may apply our hearts unto wisdom."),
        v("Isaías", "Isaiah", "60:1",
          "Levántate, resplandece; porque ha venido tu luz, y la gloria de Jehová ha nacido sobre ti.",
          "Arise, shine; for thy light is come, and the glory of the LORD is risen upon thee."),
        v("Romanos", "Romans", "12:12",
          "Gozosos en la esperanza; sufridos en la tribulación; constantes en la oración.",
          "Rejoicing in hope; patient in tribulation; continuing instant in prayer."),
        v("1 Corintios", "1 Corinthians", "16:14",
          "Todas vuestras cosas sean hechas con amor.",
          "Let all your things be done with charity."),
        v("1 Corintios", "1 Corinthians", "10:31",
          "Si, pues, coméis o bebéis, o hacéis otra cosa, hacedlo todo para la gloria de Dios.",
          "Whether therefore ye eat, or drink, or whatsoever ye do, do all to the glory of God."),
        v("2 Corintios", "2 Corinthians", "4:18",
          "No mirando nosotros las cosas que se ven, sino las que no se ven; pues las cosas que se ven son temporales, pero las que no se ven son eternas.",
          "While we look not at the things which are seen, but at the things which are not seen: for the things which are seen are temporal; but the things which are not seen are eternal."),
        v("Apocalipsis", "Revelation", "21:4",
          "Enjugará Dios toda lágrima de los ojos de ellos; y ya no habrá muerte, ni habrá más llanto, ni clamor, ni dolor; porque las primeras cosas pasaron.",
          "And God shall wipe away all tears from their eyes; and there shall be no more death, neither sorrow, nor crying, neither shall there be any more pain: for the former things are passed away."),
        v("Apocalipsis", "Revelation", "3:20",
          "He aquí, yo estoy a la puerta y llamo; si alguno oye mi voz y abre la puerta, entraré a él, y cenaré con él, y él conmigo.",
          "Behold, I stand at the door, and knock: if any man hear my voice, and open the door, I will come in to him, and will sup with him, and he with me."),
        v("Isaías", "Isaiah", "40:8",
          "Sécase la hierba, marchítase la flor; mas la palabra del Dios nuestro permanece para siempre.",
          "The grass withereth, the flower fadeth: but the word of our God shall stand for ever."),
        v("Salmos", "Psalm", "145:18",
          "Cercano está Jehová a todos los que le invocan, a todos los que le invocan de veras.",
          "The LORD is nigh unto all them that call upon him, to all that call upon him in truth."),
    ]
}

/// The back of the cover: the verse on the cover's own deep blur, set like a page. Always in
/// gold (the user's choice), whether or not the song is starred.
struct VerseFace: View {
    let verse: BibleVerse
    let backdrop: CGImage?

    private let accent = Color(red: 1.0, green: 0.84, blue: 0.45)

    /// Shorter verses are set larger; long ones still fit the square.
    private var textSize: CGFloat {
        switch verse.text.count {
        case ..<70: return 31
        case ..<140: return 26
        case ..<220: return 22
        default: return 19
        }
    }

    var body: some View {
        ZStack {
            // The same even dim as the Up Next / sound sheets (`CoverOverlayBackdrop`): a
            // vignette here read as a dark frame round the verse.
            if let backdrop {
                Image(decorative: backdrop, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .saturation(1.15)
            } else {
                Color(white: 0.14)
            }
            Color.black.opacity(0.4)

            VStack(spacing: 20) {
                VerseCross(color: accent)
                Text(verse.text)
                    .font(.system(size: textSize, weight: .regular, design: .serif))
                    .foregroundStyle(.white.opacity(0.94))
                    .multilineTextAlignment(.center)
                    .lineSpacing(textSize * 0.18)
                    .minimumScaleFactor(0.55)
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
                VStack(spacing: 5) {
                    Text(verse.reference.uppercased())
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(1.8)
                        .foregroundStyle(accent.opacity(0.95))
                    Text(verse.translation)
                        .font(.system(size: 10, weight: .medium))
                        .tracking(1.2)
                        .foregroundStyle(.white.opacity(0.36))
                }
            }
            .padding(.horizontal, 46)
            .padding(.vertical, 40)
        }
    }
}

/// A thin Latin cross in the verse's gold, with a faint glow.
private struct VerseCross: View {
    let color: Color
    private let height: CGFloat = 32
    private let width: CGFloat = 20
    private let line: CGFloat = 2.5

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: line / 2)
                .frame(width: line, height: height)
            RoundedRectangle(cornerRadius: line / 2)
                .frame(width: width, height: line)
                .offset(y: -height * 0.18)
        }
        .foregroundStyle(color.opacity(0.9))
        .shadow(color: color.opacity(0.45), radius: 6)
        .frame(width: width, height: height)
    }
}

/// Turns a view over around its vertical axis like a card, `back` on the other side. The angle
/// is animatable, so each face shows only while it faces the viewer (no cross-fade).
struct CardFlip<Back: View>: ViewModifier, Animatable {
    var angle: Double
    @ViewBuilder var back: () -> Back

    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        let showsBack = angle > 90
        ZStack {
            content
                .opacity(showsBack ? 0 : 1)
            back()
                .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
                .opacity(showsBack ? 1 : 0)
        }
        .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
    }
}

/// A tap on the trackpad's haptic motor, sent straight to it through the private
/// MultitouchSupport framework. `NSHapticFeedbackManager` does nothing while "Force Click and
/// haptic feedback" is off in System Settings, which is how the user has it; this works anyway.
/// Loaded with `dlopen` so a future macOS without these symbols just stays silent.
nonisolated enum TrackpadHaptic {
    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias GetDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias CreateActuator = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias OpenClose = @convention(c) (CFTypeRef) -> Int32
    private typealias Actuate = @convention(c) (CFTypeRef, Int32, UInt32, Float, Float) -> Int32

    /// 6 = a firm, single click-like tap.
    private static let strongTap: Int32 = 6

    /// Taps every built-in or Magic trackpad once. Falls back to AppKit's haptics if the
    /// private framework isn't there.
    static func tap() {
        DispatchQueue.global(qos: .userInteractive).async {
            if !directTap() {
                DispatchQueue.main.async {
                    NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                }
            }
        }
    }

    private static func directTap() -> Bool {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let listSym = dlsym(lib, "MTDeviceCreateList"),
              let idSym = dlsym(lib, "MTDeviceGetDeviceID"),
              let createSym = dlsym(lib, "MTActuatorCreateFromDeviceID"),
              let openSym = dlsym(lib, "MTActuatorOpen"),
              let closeSym = dlsym(lib, "MTActuatorClose"),
              let actuateSym = dlsym(lib, "MTActuatorActuate")
        else { return false }
        let list = unsafeBitCast(listSym, to: CreateList.self)
        let deviceID = unsafeBitCast(idSym, to: GetDeviceID.self)
        let create = unsafeBitCast(createSym, to: CreateActuator.self)
        let open = unsafeBitCast(openSym, to: OpenClose.self)
        let close = unsafeBitCast(closeSym, to: OpenClose.self)
        let actuate = unsafeBitCast(actuateSym, to: Actuate.self)

        guard let devices = list()?.takeRetainedValue() as? [AnyObject] else { return false }
        var tapped = false
        for device in devices {
            var id: UInt64 = 0
            guard deviceID(Unmanaged.passUnretained(device).toOpaque(), &id) == 0,
                  let actuator = create(id)?.takeRetainedValue(),
                  open(actuator) == 0 else { continue }
            if actuate(actuator, strongTap, 0, 0, 0) == 0 { tapped = true }
            // Closing straight away can cut the pulse short.
            usleep(150_000)
            _ = close(actuator)
        }
        return tapped
    }
}
